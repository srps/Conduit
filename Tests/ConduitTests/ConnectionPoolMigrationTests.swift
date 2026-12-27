// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyKernel

/// #148, #156: an upstream dial whose path a VPN transition removed is
/// closed when it completes, not inserted; the pool's sockets are swept
/// through the runtime's `OutboundSocketRegistry`.
final class ConnectionPoolMigrationTests: XCTestCase {
    private let proxy = UpstreamProxy(name: "fixture", host: "127.0.0.1", port: 9, priority: 0)

    private let events = NIOLockedValueBox<[RuntimeEvent]>([])
    /// Local addresses whose path is gone; every other socket is current.
    private let gone = NIOLockedValueBox<Set<String>>([])

    private func makeRegistry() -> OutboundSocketRegistry {
        let events = self.events, gone = self.gone
        return OutboundSocketRegistry(
            capacity: { 64 },
            paths: ClosureSocketPaths { query in
                gone.withLockedValue { $0.contains(query.local.ipAddress ?? "") } ? .stranded("address_gone") : .current
            },
            retirementLog: ConnectFailureLog(
                logger: DiscardingLogSink(), eventSink: { event in events.withLockedValue { $0.append(event) } }
            )
        )
    }

    private func makePool(
        _ transitions: OutboundSocketRegistry, logger: any LogSink = DiscardingLogSink(),
        limit: NIOLockedValueBox<Int> = NIOLockedValueBox(2)
    ) -> ConnectionPool {
        var config = ProxyConfig.testFixture()
        config.upstreams = [proxy]
        let events = self.events
        return ConnectionPool(group: MultiThreadedEventLoopGroup.singleton, logger: logger,
                              configProvider: {
                                  var current = config
                                  current.maxConnections = limit.withLockedValue { $0 }
                                  return current
                              },
                              authenticatorProvider: { _ in MockAuthenticator(scheme: "Basic", token: "fixture") },
                              eventSink: { event in events.withLockedValue { $0.append(event) } },
                              sockets: transitions)
    }

    private var retirements: [String] {
        events.withLockedValue { $0 }.filter { $0.event == LateDialRetired.event }.compactMap(\.detail)
    }

    /// Every channel `dialed` made; the test's `defer { finishDialed() }`
    /// finishes them on its thread.
    private var dialedChannels: [EmbeddedChannel] = []

    /// The registry, the pool or the test may already have closed a channel;
    /// finishing runs the cleanup that close queued.
    private func finishDialed(file: StaticString = #filePath, line: UInt = #line) {
        for channel in dialedChannels {
            XCTAssertNoThrow(try channel.finish(acceptAlreadyClosed: true), file: file, line: line)
        }
        dialedChannels.removeAll()
    }

    private func dialed(local: String? = nil) throws -> EmbeddedChannel {
        let channel = EmbeddedChannel()
        dialedChannels.append(channel)
        if let local { channel.localAddress = try SocketAddress(ipAddress: local, port: 50_000) }
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 9)).wait()
        return channel
    }

    private func acquire(
        _ channel: EmbeddedChannel, in pool: ConnectionPool, target: String = "origin.test:443"
    ) throws -> PooledUpstreamConnection {
        try pool.acquireConnection(for: proxy, target: target, mode: .freshHTTP) {
            channel.eventLoop.makeSucceededFuture(channel)
        }.wait()
    }

    private func settle(_ connections: PooledUpstreamConnection...) {
        for connection in connections { (connection.channel as? EmbeddedChannel)?.embeddedEventLoop.run() }
    }

    func testADialWhosePathIsGoneIsClosedAndFailsItsAcquisition() throws {
        defer { finishDialed() }
        let transitions = makeRegistry()
        let pool = makePool(transitions)
        let late = try dialed(local: "10.20.30.40")           // dialed over the VPN
        gone.withLockedValue { _ = $0.insert("10.20.30.40") } // which went away as it connected

        XCTAssertThrowsError(try acquire(late, in: pool, target: "http://origin.test/a?q=1")) { error in
            XCTAssertEqual(error as? ConnectionPoolError, .vpnTransitionDuringConnect)
            XCTAssertTrue(ConnectionPoolError.isLocalNonUpstreamFailure(error), "never a breaker signal")
        }
        XCTAssertFalse(late.isActive)
        XCTAssertTrue(pool.allConnectionSnapshot.isEmpty, "never handed to a request")
        XCTAssertEqual(retirements.count, 1, "reported when it happens, not at the next sweep")
        let detail = try XCTUnwrap(retirements.first)
        XCTAssertTrue(detail.hasPrefix("target="), detail)
        XCTAssertFalse(detail.contains("q=1"), "the target is sanitized: \(detail)")
        XCTAssertTrue(detail.contains(" upstream=127.0.0.1:9 reason=\(LateDialRetired.pathGone("address_gone")) "), detail)
    }

    func testADialOnACurrentPathIsInsertedAndTracked() throws {
        defer { finishDialed() }
        let transitions = makeRegistry()
        let pool = makePool(transitions)
        let fresh = try acquire(dialed(), in: pool)
        XCTAssertEqual(pool.allConnectionSnapshot.count, 1)
        XCTAssertEqual(transitions.count, 1)
        XCTAssertTrue(fresh.inUse)
        pool.closeAll()
    }

    /// A dial that completes after its pool was released (shutdown, a config
    /// restart) is closed, not handed back untracked (#159).
    func testADialOutlivingItsPoolIsClosed() throws {
        defer { finishDialed() }
        let orphan = try dialed()
        let dial = orphan.eventLoop.makePromise(of: Channel.self)
        var pool: ConnectionPool? = makePool(makeRegistry())
        let pending = try XCTUnwrap(pool).acquireConnection(for: proxy, target: "origin.test:443", mode: .freshHTTP) {
            dial.futureResult
        }
        pool = nil
        dial.succeed(orphan)
        XCTAssertThrowsError(try pending.wait()) { XCTAssertEqual($0 as? ChannelError, .ioOnClosedChannel) }
        orphan.embeddedEventLoop.run()
        XCTAssertFalse(orphan.isActive)
    }

    /// Complete a second dial inside the first's publication callback.
    /// Both connections must fit even before the first future returns (#429).
    func testOverlappingHTTPAndDedicatedCompletionsConsumeOneSlotEach() throws {
        defer { finishDialed() }
        let raw: Channel = try dialed()
        let second = raw.eventLoop.makePromise(of: Channel.self)
        let logger = FirstPublication { second.succeed(raw) }
        defer { logger.runIfPending() }
        let pool = makePool(makeRegistry(), logger: logger)
        defer { pool.closeAll() }
        let tunnel = pool.acquireConnection(for: proxy, target: "origin.test:443", mode: .dedicatedTunnel) {
            second.futureResult
        }
        let http = try acquire(dialed(), in: pool)
        XCTAssertEqual(pool.allConnectionSnapshot.count, 2, "both sockets must be published before the HTTP dial returns")
        // Settle the promise even if the publication hook goes away.
        logger.runIfPending()
        XCTAssertFalse(http.isDedicatedTunnel)
        XCTAssertTrue(try tunnel.wait().isDedicatedTunnel)
        XCTAssertThrowsError(try acquire(dialed(), in: pool)) { XCTAssertEqual($0 as? ConnectionPoolError, .poolExhausted) }
    }

    func testLiveLimitChangesOnlyAffectNewReservations() throws {
        defer { finishDialed() }
        let limit = NIOLockedValueBox(1)
        let pool = makePool(makeRegistry(), limit: limit)
        defer { pool.closeAll() }
        let a = try dialed(), b = try dialed()
        let first = a.eventLoop.makePromise(of: Channel.self)
        let second = b.eventLoop.makePromise(of: Channel.self)
        let one = pool.acquireConnection(for: proxy, target: "a:443", mode: .freshHTTP) { first.futureResult }
        XCTAssertThrowsError(try acquire(dialed(), in: pool)) { XCTAssertEqual($0 as? ConnectionPoolError, .poolExhausted) }
        limit.withLockedValue { $0 = 2 }
        let two = pool.acquireConnection(for: proxy, target: "b:443", mode: .dedicatedTunnel) { second.futureResult }
        first.succeed(a)
        XCTAssertTrue(try one.wait().channel === a)
        limit.withLockedValue { $0 = 1 }
        second.succeed(b)
        XCTAssertTrue(try two.wait().channel === b)
        XCTAssertThrowsError(try acquire(dialed(), in: pool)) { XCTAssertEqual($0 as? ConnectionPoolError, .poolExhausted) }
        XCTAssertEqual(pool.closeAll(), 2, "both previously admitted slots survive a decrease")
        XCTAssertNoThrow(try acquire(dialed(), in: pool))
        XCTAssertThrowsError(try acquire(dialed(), in: pool)) { XCTAssertEqual($0 as? ConnectionPoolError, .poolExhausted) }
    }

    func testCancellationAndFailedRegistrationFreeTheOnlySlot() throws {
        defer { finishDialed() }
        let pool = makePool(makeRegistry(), limit: NIOLockedValueBox(1))
        defer { pool.closeAll() }
        let loop = EmbeddedEventLoop()
        let cancelled = pool.acquireConnection(for: proxy, target: "a:443", mode: .dedicatedTunnel) {
            loop.makeFailedFuture(CancellationError())
        }
        XCTAssertThrowsError(try cancelled.wait()) { XCTAssertTrue($0 is CancellationError) }
        gone.withLockedValue { _ = $0.insert("10.20.30.40") }
        XCTAssertThrowsError(try acquire(dialed(local: "10.20.30.40"), in: pool)) {
            XCTAssertEqual($0 as? ConnectionPoolError, .vpnTransitionDuringConnect)
        }
        XCTAssertNoThrow(try acquire(dialed(), in: pool))
        XCTAssertEqual(pool.allConnectionSnapshot.count, 1)
    }

    /// An idempotent buffered GET whose connection the routing sweep closed
    /// fails locally instead of retrying on a fresh upstream connection:
    /// routing may have gone DIRECT (#148).
    func testAnExchangeTheSweepClosedIsNotRetriedOnAFreshUpstream() async throws {
        let accepted = NIOLockedValueBox(0)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            // Accepts and never answers, counting connections.
            .childChannelInitializer { channel in
                accepted.withLockedValue { $0 += 1 }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        var config = ProxyConfig.testFixture()
        config.upstreams = [UpstreamProxy(name: "silent", host: "127.0.0.1", port: server.localAddress!.port!, priority: 0)]
        let transitions = makeRegistry()
        let pool = ConnectionPool(group: MultiThreadedEventLoopGroup.singleton, logger: DiscardingLogSink(),
                                  configProvider: { config },
                                  authenticatorProvider: { _ in MockAuthenticator(scheme: "Basic", token: "fixture") },
                                  sockets: transitions)
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://origin.test/",
                                   headers: ["Host": "origin.test"])
        let exchange = pool.exchange(head: head, body: nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while accepted.withLockedValue({ $0 }) == 0 || pool.allConnectionSnapshot.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(transitions.closeUpstream(), 1)

        do {
            _ = try await exchange.get()
            XCTFail("the exchange must fail")
        } catch {
            XCTAssertEqual(error as? ConnectionPoolError, .vpnTransitionDuringConnect)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(accepted.withLockedValue { $0 }, 1, "no fresh upstream connection")
        XCTAssertEqual(transitions.count, 0)
        XCTAssertTrue(pool.allConnectionSnapshot.isEmpty)
        try await server.close().get()
    }

    func testTheSweepClosesEstablishedConnectionsItSelectsAndThePoolDropsThem() throws {
        defer { finishDialed() }
        let transitions = makeRegistry()
        let pool = makePool(transitions)
        let overVPN = try acquire(dialed(local: "10.20.30.40"), in: pool)
        let overWiFi = try acquire(dialed(local: "192.168.2.20"), in: pool)
        gone.withLockedValue { _ = $0.insert("10.20.30.40") }

        XCTAssertEqual(transitions.closeStranded().upstream, 1)
        settle(overVPN, overWiFi)
        XCTAssertFalse(overVPN.channel.isActive)
        XCTAssertTrue(overVPN.wasRetiredByVPNTransition)
        XCTAssertFalse(overWiFi.wasRetiredByVPNTransition)
        XCTAssertEqual(pool.allConnectionSnapshot.map(\.id), [overWiFi.id], "a closed socket leaves the pool at once")
        XCTAssertEqual(transitions.closeUpstream(), 1)
        settle(overWiFi)
        XCTAssertTrue(pool.allConnectionSnapshot.isEmpty)
    }

    /// A sweep that closes a dedicated tunnel mid-handshake fails the
    /// CONNECT at once, as a local failure, instead of after the response
    /// timeout, and the coordinator does not retry it on another upstream.
    func testASweepDuringTheCONNECTHandshakeFailsItPromptlyAndLocally() async throws {
        let accepted = NIOLockedValueBox(0)
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                accepted.withLockedValue { $0 += 1 }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        var config = ProxyConfig.testFixture()
        config.upstreamResponseTimeoutSeconds = 30
        config.upstreams = [UpstreamProxy(name: "silent", host: "127.0.0.1", port: server.localAddress!.port!, priority: 0),
                            UpstreamProxy(name: "second", host: "127.0.0.1", port: server.localAddress!.port!, priority: 1)]
        let transitions = makeRegistry()
        let pool = ConnectionPool(group: MultiThreadedEventLoopGroup.singleton, logger: DiscardingLogSink(),
                                  configProvider: { config },
                                  authenticatorProvider: { _ in MockAuthenticator(scheme: "Basic", token: "fixture") },
                                  sockets: transitions)
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: { _ in MockAuthenticator(scheme: "Basic", token: "fixture") },
                                             logger: DiscardingLogSink())
        let tunnel = coordinator.connectUpstreamTunnel(target: "origin.test:443")
        let deadline = ContinuousClock.now + .seconds(3)
        while transitions.count == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = ContinuousClock.now
        XCTAssertEqual(transitions.closeUpstream(), 1)

        do {
            _ = try await tunnel.get()
            XCTFail("the tunnel must fail")
        } catch {
            XCTAssertEqual(error as? ConnectionPoolError, .vpnTransitionDuringConnect)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "not the response timeout")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(accepted.withLockedValue { $0 }, 1, "not retried on the next upstream")
        try await server.close().get()
    }
}

/// The connection log is emitted after publication and before handoff.
private struct FirstPublication: LogSink {
    let minLevel = LogLevel.info
    private let action: NIOLockedValueBox<(@Sendable () -> Void)?>

    init(_ action: @escaping @Sendable () -> Void) {
        self.action = NIOLockedValueBox(action)
    }

    func logImpl(_ level: LogLevel, _ message: String, category: LogCategory) {
        if level == .info, category == .proxy { runIfPending() }
    }

    func runIfPending() {
        let run = action.withLockedValue { callback in
            defer { callback = nil }
            return callback
        }
        run?()
    }
}
