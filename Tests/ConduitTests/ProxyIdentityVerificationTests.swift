// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import PlatformMac
import XCTest
@testable import ProxyAuth
@testable import ProxyKernel

/// Decision 0066: the proof in the response that accepts a Kerberos handshake is checked before anything reaches the client.
final class ProxyIdentityVerificationTests: XCTestCase {
    private static let good = "Proxy-Authenticate: Negotiate \(Data("good".utf8).base64EncodedString())\r\n"
    private static let forged = "Proxy-Authenticate: Negotiate \(Data("forged".utf8).base64EncodedString())\r\n"
    private static let events = ["auth.proxy_identity_verified", "auth.proxy_identity_rejected", "auth.proxy_identity_missing"]

    // MARK: - CONNECT

    @RuntimeActor
    func testATunnelOpensWhenTheProofIsRightAndKeepsServerFirstBytes() async throws {
        let fixture = try await start(response: "HTTP/1.1 200 OK\r\n\(Self.good)\r\nSSH-2.0-early", more: "-late")
        let tunnel = try await fixture.coordinator.connectUpstreamTunnel(target: "example.com:443").get()
        let received = NIOLockedValueBox("")
        try await CONNECTCoordinator.attachRelay(Collector(received), toUpstreamTunnel: tunnel.channel).get()
        try await Self.waitUntil { received.withLockedValue { $0.hasSuffix("SSH-2.0-early-late") } }
        XCTAssertEqual(fixture.identityEvents(), ["auth.proxy_identity_verified"])
    }

    @RuntimeActor
    func testATunnelIsRefusedWhenTheProofIsWrong() async throws {
        let fixture = try await start(response: "HTTP/1.1 200 OK\r\n\(Self.forged)\r\n")
        do {
            _ = try await fixture.coordinator.connectUpstreamTunnel(target: "example.com:443").get()
            XCTFail("a proxy with a wrong identity proof got a tunnel")
        } catch {
            XCTAssertTrue(error is ProxyIdentityRejected, "\(error)")
        }
        XCTAssertEqual(fixture.identityEvents(), ["auth.proxy_identity_rejected"])
        try await Self.waitUntil { fixture.closed.withLockedValue { $0 } == 1 }
    }

    // MARK: - HTTP exchange

    @RuntimeActor
    func testAResponseIsDeliveredWholeWhenTheProofIsRight() async throws {
        let fixture = try await start(response: "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\(Self.good)\r\nearly", more: "late")
        let response = try await fixture.exchange()
        XCTAssertEqual(String(buffer: response.body), "earlylate")
        XCTAssertEqual(fixture.identityEvents(), ["auth.proxy_identity_verified"])
    }

    /// The close can arrive while the proof is checked, and it is what ends this response.
    @RuntimeActor
    func testAResponseEndedByTheCloseIsDeliveredWhenTheProofIsRight() async throws {
        let fixture = try await start(
            response: "HTTP/1.1 200 OK\r\nConnection: close\r\n\(Self.good)\r\nbody", closes: true, verifyDelay: 0.1)
        let response = try await fixture.exchange()
        XCTAssertEqual(String(buffer: response.body), "body")
    }

    @RuntimeActor
    func testAResponseIsWithheldWhenTheProofIsWrong() async throws {
        let fixture = try await start(response: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\(Self.forged)\r\nOK")
        do {
            _ = try await fixture.exchange()
            XCTFail("a proxy with a wrong identity proof had its response delivered")
        } catch {
            XCTAssertTrue(error is ProxyIdentityRejected, "\(error)")
        }
        XCTAssertEqual(fixture.identityEvents(), ["auth.proxy_identity_rejected"])
    }

    @RuntimeActor
    func testAProofThatIsNotATokenIsRefusedOnBothPaths() async throws {
        for malformed in ["Negotiate a b", "Negotiate %%%"] {
            let fixture = try await start(
                response: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nProxy-Authenticate: \(malformed)\r\n\r\n")
            do {
                _ = try await fixture.coordinator.connectUpstreamTunnel(target: "example.com:443").get()
                XCTFail("\(malformed): got a tunnel")
            } catch { XCTAssertTrue(error is ProxyIdentityRejected, "\(error)") }
            do {
                _ = try await fixture.exchange()
                XCTFail("\(malformed): had its response delivered")
            } catch { XCTAssertTrue(error is ProxyIdentityRejected, "\(error)") }
        }
    }

    // MARK: - Missing proofs, and what the authenticator reports

    @RuntimeActor
    func testAProxyThatNeverSendsAProofIsUsedWithoutAnEvent() async throws {
        let fixture = try await start(response: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
        _ = try await fixture.exchange()
        XCTAssertEqual(fixture.identityEvents(), [])
    }

    func testAProofThatStopsComingIsReported() throws {
        let log = RuntimeEventLog()
        let upstream = UpstreamProxy(name: "Mock", host: "proxy.test", port: 8080, priority: 0)
        let provider = Self.provider(upstream: upstream, log: log, verifyDelay: 0)
        let good = ["Negotiate \(Data("good".utf8).base64EncodedString())"]
        XCTAssertEqual(try provider(upstream).verifyProxyIdentity(headerValues: good, host: "proxy.test"), .verified)
        XCTAssertEqual(try provider(upstream).verifyProxyIdentity(headerValues: good, host: "proxy.test"), .verified)
        XCTAssertEqual(try provider(upstream).verifyProxyIdentity(headerValues: [], host: "proxy.test"), .missing)
        XCTAssertThrowsError(try provider(upstream).verifyProxyIdentity(headerValues: ["Negotiate %%%"], host: "proxy.test"))
        XCTAssertEqual(log.events.map(\.event), [
            "auth.proxy_identity_verified", "auth.proxy_identity_missing", "auth.proxy_identity_rejected"])
    }

    func testTheRealProviderRefusesAProofItHasNoHandshakeFor() {
        XCTAssertThrowsError(try SystemGSSTokenProvider().verifyAcceptor(host: "proxy.test", token: Data([1, 2, 3]))) {
            XCTAssertEqual(($0 as? ProxyIdentityRejected)?.detail, "no_context")
        }
    }

    // MARK: - Fixture

    private struct Fixture {
        let pool: ConnectionPool
        let coordinator: CONNECTCoordinator
        let log: RuntimeEventLog
        let closed: NIOLockedValueBox<Int>

        func identityEvents() -> [String] {
            log.events.map(\.event).filter(ProxyIdentityVerificationTests.events.contains)
        }

        @RuntimeActor
        func exchange() async throws -> UpstreamExchangeResponse {
            let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://example.com/")
            return try await pool.exchange(head: head, body: nil).get()
        }
    }

    private static func provider(
        upstream: UpstreamProxy, log: RuntimeEventLog, verifyDelay: TimeInterval, throughWorker: Bool = false
    ) -> @Sendable (UpstreamProxy) throws -> ProxyAuthenticator {
        var config = ProxyConfig.testFixture()
        config.auth.mode = .systemNegotiated
        config.upstreams = [upstream]
        let frozen = config
        let make: @Sendable () -> any GSSTokenProvider = { ScriptedGSS(verifyDelay: verifyDelay) }
        let worker = FakeKerberosWorkerLauncher {
            let server = KerberosHandshakeWorker(make: make)
            return FakeKerberosWorkerChannel(reply: server.handle)
        }
        return credentialBasedAuthenticatorProvider(
            configProvider: { frozen }, credentialProvider: NoCredentials(),
            kerberosWorker: throughWorker ? worker : nil, eventSink: { log.append($0) },
            kerberosTokenProvider: throughWorker ? nil : make)
    }

    @RuntimeActor
    private func start(
        response: String, more: String? = nil, closes: Bool = false, verifyDelay: TimeInterval = 0.03
    ) async throws -> Fixture {
        let group = MultiThreadedEventLoopGroup.singleton
        let closed = NIOLockedValueBox(0)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.closeFuture.whenComplete { _ in closed.withLockedValue { $0 += 1 } }
                return channel.pipeline.addHandler(CannedProxy(response: response, more: more, closes: closes))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let upstream = UpstreamProxy(name: "Mock", host: "127.0.0.1", port: try XCTUnwrap(listener.localAddress?.port), priority: 0)
        var config = ProxyConfig.testFixture()
        config.connectionCheckTimeoutMS = 5000
        config.upstreams = [upstream]
        let frozen = config
        let log = RuntimeEventLog()
        let provider = Self.provider(upstream: upstream, log: log, verifyDelay: verifyDelay, throughWorker: true)
        let pool = ConnectionPool(group: group, logger: DiscardingLogSink(), configProvider: { frozen }, authenticatorProvider: provider)
        addTeardownBlock {
            pool.closeAll()
            try? await listener.close().get()
        }
        return Fixture(
            pool: pool,
            coordinator: CONNECTCoordinator(pool: pool, authenticatorProvider: provider, logger: DiscardingLogSink()),
            log: log, closed: closed)
    }

    @RuntimeActor
    private static func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the condition did not hold within 2 s")
    }
}

private struct NoCredentials: CredentialProvider {
    func credentials(for upstream: UpstreamProxy) throws -> ProxyCredentials? { nil }
    func setCredentials(_ credentials: ProxyCredentials, for upstream: UpstreamProxy) throws {}
}

/// Accepts the proof `good` only, after `verifyDelay`.
private final class ScriptedGSS: GSSTokenProvider {
    let verifyDelay: TimeInterval
    init(verifyDelay: TimeInterval) { self.verifyDelay = verifyDelay }
    func generateToken(host: String, inputToken: Data?) throws -> Data? { Data("client".utf8) }
    func verifyAcceptor(host: String, token: Data) throws {
        Thread.sleep(forTimeInterval: verifyDelay)
        guard token == Data("good".utf8) else { throw ProxyIdentityRejected.malformed }
    }
    func resetContext() {}
}

/// Answers the first request with `response`, then sends `more` while the proof is still being checked.
private final class CannedProxy: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let response: String
    private let more: String?
    private let closes: Bool
    private var received = ""
    private var answered = false

    init(response: String, more: String?, closes: Bool) {
        self.response = response
        self.more = more
        self.closes = closes
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        received += String(buffer: unwrapInboundIn(data))
        guard !answered, received.contains("\r\n\r\n") else { return }
        answered = true
        let channel = context.channel
        channel.writeAndFlush(ByteBuffer(string: response), promise: nil)
        if let more {
            channel.eventLoop.scheduleTask(in: .milliseconds(10)) {
                channel.writeAndFlush(ByteBuffer(string: more), promise: nil)
            }
        }
        if closes { channel.close(promise: nil) }
    }
}

private final class Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let received: NIOLockedValueBox<String>
    init(_ received: NIOLockedValueBox<String>) { self.received = received }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let text = String(buffer: unwrapInboundIn(data))
        received.withLockedValue { $0 += text }
    }
}
