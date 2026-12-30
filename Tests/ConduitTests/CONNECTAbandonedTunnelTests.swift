// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyKernel

/// A client that hangs up after its CONNECT reached the upstream, but before the upstream's 200 arrives, leaves an
/// established upstream tunnel nobody will relay. The handshake handler has paused its reads, so nothing else ever
/// notices the upstream close it: the proxy itself must close it and release its pool slot and socket registration.
final class CONNECTAbandonedTunnelTests: XCTestCase {
    private let group = MultiThreadedEventLoopGroup.singleton

    func testAClientThatLeavesBeforeTheTunnelIsAttachedReleasesTheUpstream() async throws {
        let upstream = try await HeldConnectUpstream.start(group: group)
        addTeardownBlock { await upstream.stop() }

        var config = ProxyConfig.testFixture()
        config.localPort = 0
        config.socksEnabled = false
        config.pacRoutingEnabled = false
        config.noProxyHosts = []
        config.upstreams = [UpstreamProxy(name: "corp", host: "127.0.0.1", port: upstream.port, priority: 0)]
        let fixed = config
        let pool = ConnectionPool(group: group, logger: DiscardingLogSink(), configProvider: { fixed },
                                  authenticatorProvider: { _ in PassThroughAuthenticator() })
        addTeardownBlock { pool.closeAll(scope: .all) }
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: { _ in PassThroughAuthenticator() }, logger: DiscardingLogSink())
        let detector = DirectConnectDetector(group: group, logger: DiscardingLogSink())
        let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
        let clientsGone = NIOLockedValueBox(0)

        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                let handler = HTTPProxyHandler(
                    pool: pool, connectCoordinator: coordinator, logger: DiscardingLogSink(), configProvider: { fixed },
                    directModeProvider: { (false, .none) }, directConnectDetector: detector, pacRoutingEngine: nil,
                    gatewayMode: false, authSource: nil,
                    onConnectionOpened: { _ in }, onConnectionClosed: { _ in }, onConnectionActivity: { _ in },
                    onRequestCompleted: { outcome, _ in outcomes.withLockedValue { $0.append(outcome) } }
                )
                channel.closeFuture.whenComplete { _ in clientsGone.withLockedValue { $0 += 1 } }
                do {
                    let sync = channel.pipeline.syncOperations
                    try sync.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes), maximumBufferSize: nil), name: ProxyPipelineNames.serverDecoder)
                    try sync.addHandler(HTTPResponseEncoder(), name: ProxyPipelineNames.serverEncoder)
                    try sync.addHandler(HTTPExpectContinueHandler(), name: ProxyPipelineNames.serverExpectContinue)
                    try sync.addHandler(handler, name: ProxyPipelineNames.serverHandler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        addTeardownBlock { try await listener.close().get() }
        let port = try XCTUnwrap(listener.localAddress?.port)

        let tunnels = 3
        var clients: [Channel] = []
        for _ in 0..<tunnels {
            let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
            try await client.writeAndFlush(client.allocator.buffer(string: "CONNECT origin.example:443 HTTP/1.1\r\nHost: origin.example:443\r\n\r\n")).get()
            clients.append(client)
        }
        // A client that leaves sooner has no CONNECT written for it (#310).
        try await waitUntil { upstream.heldCount == tunnels }
        XCTAssertEqual(upstream.heldCount, tunnels, "every CONNECT reached the upstream before its client left")
        clients.forEach { $0.close(promise: nil) }
        try await waitUntil { clientsGone.withLockedValue { $0 } == tunnels }
        XCTAssertEqual(clientsGone.withLockedValue { $0 }, tunnels, "the proxy saw every client close")

        upstream.releaseConnects()
        try await waitUntil { outcomes.withLockedValue { $0.count } == tunnels }
        XCTAssertEqual(outcomes.withLockedValue { $0 }, Array(repeating: .failed(.client), count: tunnels))

        try await waitUntil { upstream.openCount == 0 && pool.allConnectionSnapshot.isEmpty && pool.socketRegistry.count == 0 }
        XCTAssertEqual(upstream.openCount, 0, "the proxy closed every abandoned upstream tunnel")
        XCTAssertEqual(pool.allConnectionSnapshot.count, 0, "no abandoned tunnel holds a pool slot")
        XCTAssertEqual(pool.socketRegistry.count, 0, "no abandoned tunnel holds a socket registration")
    }

    /// Polls a condition; the deadline only keeps a regression from hanging the suite.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class PassThroughAuthenticator: ProxyAuthenticator, @unchecked Sendable {
    let scheme = "Negotiate"
    func initialToken(for host: String) throws -> String { "Negotiate stub" }
    func processChallenge(headerValues: [String], host: String) throws -> String? { nil }
    func canHandle(scheme: String) -> Bool { true }
    func reset() {}
}

/// An upstream that reads each CONNECT head and holds its 200 until `releaseConnects()`, and counts those the proxy has
/// not closed.
private final class HeldConnectUpstream: @unchecked Sendable {
    private let channel: Channel
    private let held: NIOLockedValueBox<[Channel]>

    private init(channel: Channel, held: NIOLockedValueBox<[Channel]>) {
        self.channel = channel
        self.held = held
    }

    var port: Int { channel.localAddress?.port ?? 0 }
    var heldCount: Int { held.withLockedValue { $0.count } }
    /// Connections that sent a CONNECT and are still open.
    var openCount: Int { held.withLockedValue { $0.filter(\.isActive).count } }

    static func start(group: EventLoopGroup) async throws -> HeldConnectUpstream {
        let held = NIOLockedValueBox<[Channel]>([])
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                return child.pipeline.addHandler(HeadReader(held: held))
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return HeldConnectUpstream(channel: channel, held: held)
    }

    func releaseConnects() {
        for child in held.withLockedValue({ $0 }) {
            child.writeAndFlush(child.allocator.buffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n"), promise: nil)
        }
    }

    func stop() async {
        for child in held.withLockedValue({ $0 }) { try? await child.close().get() }
        try? await channel.close().get()
    }

    private final class HeadReader: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let held: NIOLockedValueBox<[Channel]>
        private var text = ""

        init(held: NIOLockedValueBox<[Channel]>) { self.held = held }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            guard !text.contains("\r\n\r\n") else { return }
            text += buffer.readString(length: buffer.readableBytes) ?? ""
            if text.contains("\r\n\r\n") { held.withLockedValue { $0.append(context.channel) } }
        }
    }
}
