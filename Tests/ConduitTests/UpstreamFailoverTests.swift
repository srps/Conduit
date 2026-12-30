// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyAuth
@testable import ProxyKernel

final class UpstreamFailoverTests: XCTestCase {

    private static let deadDialTimeout: TimeInterval = 0.05

    private func makeConfig(upstreams: [UpstreamProxy]) -> ProxyConfig {
        var config = ProxyConfig.testFixture()
        config.upstreams = upstreams
        // Bounds each dead-upstream dial; the failover pools lower the pool's
        // 500 ms floor to this so it applies.
        config.upstreamConnectTimeoutSeconds = Self.deadDialTimeout
        return config
    }

    // MARK: - CONNECTCoordinator failover

    @MainActor
    func testConnectTunnelFailsOverToNextUpstream() async {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let config = makeConfig(upstreams: [
            UpstreamProxy(name: "Dead1", host: "192.0.2.1", port: 9999, priority: 0),
            UpstreamProxy(name: "Dead2", host: "192.0.2.2", port: 9999, priority: 1),
            UpstreamProxy(name: "Dead3", host: "192.0.2.3", port: 9999, priority: 2)
        ])

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in
                NTLMAuthenticator(credentials: ProxyCredentials(username: "test", domain: "D", workstation: "W", ntHash: SecretBytes.repeating(0, count: 16)))
            },
            minimumConnectTimeout: Self.deadDialTimeout
        )

        let coordinator = CONNECTCoordinator(
            pool: pool,
            authenticatorProvider: { _ in
                NTLMAuthenticator(credentials: ProxyCredentials(username: "test", domain: "D", workstation: "W", ntHash: SecretBytes.repeating(0, count: 16)))
            },
            logger: logger
        )

        let start = Date()
        do {
            _ = try await coordinator.connectUpstreamTunnel(target: "example.com:443").get()
            XCTFail("Should have failed after exhausting all upstreams")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 5, "Failover through 3 dead upstreams at a 50 ms timeout should complete in <5s")
            let switched = pool.activeUpstream()
            XCTAssertNotNil(switched, "Pool should have cycled through upstreams during failover")
        }

        pool.closeAll()
    }

    @MainActor
    func testConnectTunnelFailoverCyclesThroughAllUpstreams() async {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let config = makeConfig(upstreams: [
            UpstreamProxy(name: "A", host: "192.0.2.1", port: 9999, priority: 0),
            UpstreamProxy(name: "B", host: "192.0.2.2", port: 9999, priority: 1)
        ])

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials },
            minimumConnectTimeout: Self.deadDialTimeout
        )

        let coordinator = CONNECTCoordinator(
            pool: pool,
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials },
            logger: logger
        )

        let start = Date()
        do {
            _ = try await coordinator.connectUpstreamTunnel(target: "test.com:443").get()
            XCTFail("Should have failed")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 3, "Failover through 2 dead upstreams should complete quickly")
        }

        pool.closeAll()
    }

    @MainActor
    func testConnectTunnelWithNoUpstreamsFailsImmediately() async {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        let config = makeConfig(upstreams: [])

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials }
        )

        let coordinator = CONNECTCoordinator(
            pool: pool,
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials },
            logger: logger
        )

        let start = Date()
        do {
            _ = try await coordinator.connectUpstreamTunnel(target: "test.com:443").get()
            XCTFail("Should have failed immediately")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 1, "No upstreams should fail instantly")
        }
    }

    // MARK: - No upstream is asked twice (#310)

    private struct Failover {
        let upstreams: [ScriptedUpstream]
        let proxies: [UpstreamProxy]
        let coordinator: CONNECTCoordinator
        let events: NIOLockedValueBox<[RuntimeEvent]>

        /// The endpoint that opened the tunnel. The caller's assertions are about who was asked.
        func connect(_ target: String, chain: [UpstreamProxy] = []) async throws -> String {
            let tunnel = try await coordinator.connectUpstreamTunnel(target: target, proxyChain: chain).get()
            try await tunnel.channel.close().get()
            return tunnel.endpoint
        }

        func asked(_ target: String) -> [Int] {
            upstreams.map { upstream in upstream.requestLines.filter { $0.hasPrefix("CONNECT \(target) ") }.count }
        }
    }

    /// Upstreams that open every tunnel, except those whose index is in `refusing`, which answer 502.
    private func makeFailover(_ count: Int, refusing: NIOLockedValueBox<Set<Int>>) async throws -> Failover {
        let group = MultiThreadedEventLoopGroup.singleton
        var upstreams: [ScriptedUpstream] = []
        for index in 0..<count {
            let upstream = ScriptedUpstream { _, _ in refusing.withLockedValue { $0.contains(index) } ? .status(502) : .ok }
            try await upstream.start(group: group)
            addTeardownBlock { try await upstream.stop() }
            upstreams.append(upstream)
        }
        let proxies = upstreams.enumerated().map { index, upstream in
            UpstreamProxy(name: "u\(index)", host: "127.0.0.1", port: upstream.port, priority: index)
        }
        var config = ProxyConfig.testFixture()
        config.upstreams = proxies
        let fixed = config, events = NIOLockedValueBox<[RuntimeEvent]>([])
        let sink: @Sendable (RuntimeEvent) -> Void = { event in events.withLockedValue { $0.append(event) } }
        let authenticator: @Sendable (UpstreamProxy) throws -> ProxyAuthenticator = { _ in MockAuthenticator(scheme: "Basic", token: "fixture") }
        let pool = ConnectionPool(
            group: group, logger: DiscardingLogSink(), configProvider: { fixed }, authenticatorProvider: authenticator, eventSink: sink
        )
        addTeardownBlock { pool.closeAll() }
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: authenticator, logger: DiscardingLogSink(), eventSink: sink)
        return Failover(upstreams: upstreams, proxies: proxies, coordinator: coordinator, events: events)
    }

    /// The upstream that served before has the better latency, which the choice prefers, so a retry used to ask it again.
    func testARetryReachesTheLiveUpstreamAndTheEventNamesIt() async throws {
        let refusing = NIOLockedValueBox<Set<Int>>([])
        let failover = try await makeFailover(2, refusing: refusing)
        let first = try await failover.connect("before.test:443")
        let dead = try XCTUnwrap(failover.proxies.firstIndex { $0.endpoint == first })
        refusing.withLockedValue { $0 = [dead] }

        for request in 0..<4 {
            let target = "after\(request).test:443"
            let opened = try await failover.connect(target)
            XCTAssertEqual(opened, failover.proxies[1 - dead].endpoint)
            XCTAssertLessThanOrEqual(failover.asked(target).max() ?? 0, 1, "\(target) asked an upstream twice (#310)")
        }
        let moves = failover.events.withLockedValue { $0 }.filter { $0.event == "upstream.failover" }.compactMap(\.detail)
        XCTAssertEqual(moves.count, 1, "repeats of one move are counted, not reported")
        XCTAssertTrue(
            moves.first?.contains("from=\(first) to=\(failover.proxies[1 - dead].endpoint) reason=status_502 attempt=2") == true, "\(moves)"
        )
    }

    func testARequestAsksEveryUpstreamOnceBeforeItFails() async throws {
        let failover = try await makeFailover(3, refusing: NIOLockedValueBox([0, 1, 2]))
        for request in 0..<3 {
            let target = "none\(request).test:443"
            do {
                _ = try await failover.connect(target)
                XCTFail("every upstream refuses")
            } catch {
                XCTAssertEqual(error as? ConnectionPoolError, .upstreamReturnedStatus(502, target: target))
            }
            XCTAssertEqual(failover.asked(target), [1, 1, 1])
        }
    }

    /// A PAC script can name one proxy twice. The parser gives each mention its own identity.
    func testAPACChainKeepsItsOrderAndAsksARepeatedProxyOnce() async throws {
        let failover = try await makeFailover(3, refusing: NIOLockedValueBox([2, 0]))
        let again = UpstreamProxy(name: "again", host: "127.0.0.1", port: failover.proxies[2].port, priority: 0)
        let chain = [failover.proxies[2], again, failover.proxies[0], failover.proxies[1]]
        let opened = try await failover.connect("pac.test:443", chain: chain)
        XCTAssertEqual(opened, failover.proxies[1].endpoint)
        XCTAssertEqual(failover.asked("pac.test:443"), [1, 1, 1])
        let moves = failover.events.withLockedValue { $0 }.filter { $0.event == "upstream.failover" }.compactMap(\.detail)
        XCTAssertEqual(moves.map { $0.components(separatedBy: " ").first { $0.hasPrefix("to=") } },
                       ["to=\(failover.proxies[0].endpoint)", "to=\(failover.proxies[1].endpoint)"])
    }

    // MARK: - Pool rotation after failover

    @MainActor
    func testSwitchToNextUpstreamWrapsWithFixtureProxies() {
        let logger = DiscardingLogSink()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let config = ProxyConfig.testFixture()

        let pool = ConnectionPool(
            group: group,
            logger: logger,
            configProvider: { config },
            authenticatorProvider: { _ in throw CredentialManagerError.missingCredentials }
        )

        let first = pool.activeUpstream()
        for _ in 0..<config.enabledUpstreams.count {
            _ = pool.switchToNextUpstream()
        }
        let afterFullCycle = pool.activeUpstream()
        XCTAssertEqual(first, afterFullCycle, "Should wrap around after cycling through every upstream")

        pool.closeAll()
    }
}
