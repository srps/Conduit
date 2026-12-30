// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
@testable import ProxyKernel

/// An upstream connection belongs on the event loop of the client channel it
/// serves, so the pair's handlers and buffers never cross loops. The pool
/// dials there, takes an idle connection on that loop first, and still reuses
/// one on another loop rather than dial: a new connection costs the upstream
/// an authentication handshake.
///
/// The upstream names the connection each request arrived on by its peer
/// port, so the tests read which connection an exchange used from the wire.
final class UpstreamLoopPinningTests: XCTestCase {
    private let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://example.com/")

    func testAStreamingExchangeWithNothingIdleDialsOnTheClientLoop() async throws {
        let poolGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock {
            try await poolGroup.shutdownGracefully()
            try await clientGroup.shutdownGracefully()
        }
        let upstream = try await startUpstream(on: poolGroup)
        let client = try await connectClient(on: clientGroup.next(), sinkGroup: clientGroup)
        let pool = makePool(group: poolGroup, upstreamPort: upstream.port)
        defer { pool.closeAll() }

        _ = try await pool.streamingExchange(head: head, body: nil, clientChannel: client).get()

        let connections = pool.allConnectionSnapshot
        XCTAssertEqual(connections.count, 1)
        XCTAssertTrue(
            connections.allSatisfy { $0.channel.eventLoop === client.eventLoop },
            "the upstream connection was dialed on a loop other than its client's"
        )
    }

    /// Never a dial where a reuse would do. This held before connections were
    /// pinned to loops; it pins the rule that loop preference must not break.
    func testAnIdleConnectionOnAnotherLoopIsReusedRatherThanDialing() async throws {
        let poolGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock {
            try await poolGroup.shutdownGracefully()
            try await clientGroup.shutdownGracefully()
        }
        let upstream = try await startUpstream(on: poolGroup)
        let client = try await connectClient(on: clientGroup.next(), sinkGroup: clientGroup)
        let pool = makePool(group: poolGroup, upstreamPort: upstream.port)
        defer { pool.closeAll() }

        try await pool.prewarmConnections().get()
        let idle = pool.allConnectionSnapshot
        XCTAssertEqual(idle.count, 1)
        XCTAssertFalse(idle.contains { $0.channel.eventLoop === client.eventLoop })

        _ = try await pool.streamingExchange(head: head, body: nil, clientChannel: client).get()

        XCTAssertEqual(pool.allConnectionSnapshot.map(\.id), idle.map(\.id), "the exchange dialed instead of reusing")
        XCTAssertEqual(upstream.observed.withLockedValue { $0.accepted }, 1)
        let idlePort = try await XCTUnwrap(idle.first).channel.connectedLocalPort()
        XCTAssertEqual(upstream.observed.withLockedValue { $0.requestPeerPorts }, [idlePort])
    }

    func testAnIdleConnectionOnTheClientLoopIsTakenFirst() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        addTeardownBlock { try await group.shutdownGracefully() }
        let loops = Array(group.makeIterator())
        let upstream = try await startUpstream(on: group)
        var clients: [Channel] = []
        for loop in loops {
            clients.append(try await connectClient(on: loop, sinkGroup: group))
        }
        let pool = makePool(group: group, upstreamPort: upstream.port)
        defer { pool.closeAll() }

        try await pool.prewarmConnections(perUpstream: 2).get()
        let idle = pool.allConnectionSnapshot
        XCTAssertEqual(
            Set(idle.map { ObjectIdentifier($0.channel.eventLoop) }), Set(loops.map { ObjectIdentifier($0) }),
            "prewarming one connection per loop must put one on each"
        )

        // Both orders: taking the last released, whatever its loop, gets one of them wrong.
        for client in clients + clients.reversed() {
            let before = upstream.observed.withLockedValue { $0.requestPeerPorts.count }
            _ = try await pool.streamingExchange(head: head, body: nil, clientChannel: client).get()
            let used = upstream.observed.withLockedValue { $0.requestPeerPorts.dropFirst(before).first }
            let own = try await XCTUnwrap(idle.first { $0.channel.eventLoop === client.eventLoop }).channel.connectedLocalPort()
            XCTAssertEqual(used, own, "the exchange did not ride the idle connection on its client's loop")
        }
        XCTAssertEqual(upstream.observed.withLockedValue { $0.accepted }, 2, "an exchange dialed although connections were idle")
    }

    func testADedicatedTunnelIsDialedOnTheClientLoop() async throws {
        let poolGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clientGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        addTeardownBlock {
            try await poolGroup.shutdownGracefully()
            try await clientGroup.shutdownGracefully()
        }
        let upstream = try await startUpstream(on: poolGroup)
        let pool = makePool(group: poolGroup, upstreamPort: upstream.port)
        defer { pool.closeAll() }
        let coordinator = CONNECTCoordinator(
            pool: pool, authenticatorProvider: { _ in PinningTestAuthenticator() }, logger: DiscardingLogSink()
        )
        let client = try await ServerBootstrap(group: clientGroup).bind(host: "127.0.0.1", port: 0).get()

        let tunnel = try await coordinator.connectUpstreamTunnel(target: "origin.test:443", for: client).get()

        XCTAssertTrue(tunnel.channel.eventLoop === client.eventLoop, "the tunnel was dialed on a loop other than its client's")
        try await tunnel.channel.close().get()
        try await client.close().get()
    }

    // MARK: - Fixtures

    private struct Upstream {
        let port: Int
        let observed: NIOLockedValueBox<UpstreamObservation>
    }

    private func startUpstream(on group: EventLoopGroup) async throws -> Upstream {
        let observed = NIOLockedValueBox(UpstreamObservation())
        let server = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                observed.withLockedValue { $0.accepted += 1 }
                return channel.pipeline.addHandler(PortNamingUpstream(observed: observed))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        addTeardownBlock { try? await server.close().get() }
        return Upstream(port: try XCTUnwrap(server.localAddress?.port), observed: observed)
    }

    /// A real client channel on `loop`, carrying the response encoder so the
    /// pool's `HTTPServerResponsePart` writes encode. Its peer drops them.
    private func connectClient(on loop: EventLoop, sinkGroup: EventLoopGroup) async throws -> Channel {
        let sink = try await ServerBootstrap(group: sinkGroup)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0)
            .get()
        addTeardownBlock { try? await sink.close().get() }
        let client = try await ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(HTTPResponseEncoder()) }
            }
            .connect(host: "127.0.0.1", port: try XCTUnwrap(sink.localAddress?.port))
            .get()
        addTeardownBlock { try? await client.close().get() }
        XCTAssertTrue(client.eventLoop === loop)
        return client
    }

    private func makePool(group: EventLoopGroup, upstreamPort: Int) -> ConnectionPool {
        var config = ProxyConfig.testFixture()
        config.upstreams = [UpstreamProxy(name: "Mock", host: "127.0.0.1", port: upstreamPort, priority: 0)]
        let frozen = config
        return ConnectionPool(
            group: group,
            logger: DiscardingLogSink(),
            configProvider: { frozen },
            authenticatorProvider: { _ in PinningTestAuthenticator() }
        )
    }
}

private struct UpstreamObservation: Sendable {
    var accepted = 0
    /// The peer port of the connection each request arrived on, in arrival order.
    var requestPeerPorts: [Int] = []
}

/// Answers every request head `200`, a `CONNECT` included, and records the
/// connection it arrived on.
private final class PortNamingUpstream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let observed: NIOLockedValueBox<UpstreamObservation>
    private var received = ""

    init(observed: NIOLockedValueBox<UpstreamObservation>) {
        self.observed = observed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readString(length: buffer.readableBytes) ?? ""
        while let end = received.range(of: "\r\n\r\n") {
            received.removeSubrange(..<end.upperBound)
            if let port = context.remoteAddress?.port {
                observed.withLockedValue { $0.requestPeerPorts.append(port) }
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"
            context.writeAndFlush(NIOAny(ByteBuffer(string: response)), promise: nil)
        }
    }
}

private final class PinningTestAuthenticator: ProxyAuthenticator, @unchecked Sendable {
    let scheme = "Negotiate"
    func initialToken(for host: String) throws -> String { "Negotiate dGVzdA==" }
    func processChallenge(headerValues: [String], host: String) throws -> String? { nil }
    func canHandle(scheme: String) -> Bool { scheme.caseInsensitiveCompare("Negotiate") == .orderedSame }
    func reset() {}
}
