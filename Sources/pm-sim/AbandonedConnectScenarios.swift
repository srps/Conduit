// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ProxyKernel

/// HTTP and SOCKS5 clients that hang up after their CONNECT reached the upstream, before the
/// upstream's 200 arrives, leave tunnels no relay will take. Each one is the
/// client's failure, and the proxy closes its upstream connection: none stays
/// open at the upstream or in the outbound socket registry.
enum AbandonedConnectScenarios {
    private struct Failure: Error { let message: String }

    @RuntimeActor
    static func run(verbose: Bool) async throws -> ScenarioResult {
        let name = "connect-abandoned-before-tunnel"
        let group = MultiThreadedEventLoopGroup.singleton
        let started = Date()
        let tunnels = 40

        let upstream = HeldConnectUpstream()
        ScenarioCleanup.register { upstream.stop() }
        try await upstream.start(group: group)

        var config = GenericDefaults.shared.makeConfig()
        config.localHost = "127.0.0.1"
        config.localPort = 0
        config.socksEnabled = true
        config.socksPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.noProxyHosts = []
        config.forceProxyHosts = []
        config.upstreams = [UpstreamProxy(name: "Held", host: "127.0.0.1", port: upstream.port, priority: 0)]
        let fixed = config

        let sockets = OutboundSocketRegistry.standalone()
        let audit = RecordingConnectionAuditSink(capacity: tunnels * 2 + 1)
        let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
        let server = LocalProxyServer(
            logger: ConsoleLogSink(minLevel: verbose ? .debug : .warning), configProvider: { fixed },
            directModeProvider: { (false, .none) },
            authenticatorProvider: { _ in MockAuthenticator() },
            directConnectDetector: DirectConnectDetector(group: group, logger: DiscardingLogSink()),
            pacRoutingEngine: nil, auditSink: audit, onConnectionOpened: { _ in }, onConnectionClosed: { _ in },
            onRequestCompleted: { outcome, _ in outcomes.withLockedValue { $0.append(outcome) } },
            sockets: sockets
        )
        try await server.start()
        ScenarioCleanup.register { await server.stop() }
        guard let httpPort = server.listeningPort, let socksPort = server.socksListeningPort else {
            throw Failure(message: "HTTP or SOCKS listener missing")
        }
        // The start's prewarm leaves one idle pooled connection registered.
        try await waitUntil { sockets.count > 0 }
        let baseline = sockets.count

        var assertions: [ScenarioAssertion] = []
        var notes: [String] = []
        for (leg, port) in [("http", httpPort), ("socks5", socksPort)] {
            upstream.reset()
            for index in 0..<tunnels {
                let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
                let host = "origin-\(index).example"
                let request: [UInt8] = leg == "http"
                    ? Array("CONNECT \(host):443 HTTP/1.1\r\nHost: \(host):443\r\n\r\n".utf8)
                    : [0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, UInt8(host.utf8.count)] + Array(host.utf8) + [0x01, 0xbb]
                var buffer = client.allocator.buffer(capacity: request.count)
                buffer.writeBytes(request)
                try await client.writeAndFlush(buffer).get()
                client.close(promise: nil)
            }
            try await waitUntil { upstream.heldCount == tunnels && server.inboundConnectionCount == 0 }
            let held = upstream.heldCount
            let sawClientsLeave = server.inboundConnectionCount == 0

            upstream.releaseConnects()
            try await waitUntil { upstream.openCount == 0 && sockets.count == baseline }
            let stillOpen = upstream.openCount
            let registered = sockets.count
            notes.append("\(leg): held=\(held) upstreamOpen=\(stillOpen) registry=\(registered) baseline=\(baseline)")
            assertions += [
                .init("\(leg): every CONNECT reached the upstream before its client left", held == tunnels && sawClientsLeave),
                .init("\(leg): the proxy closed every abandoned upstream connection", stillOpen == 0),
                .init("\(leg): the outbound socket registry returned to its prewarmed baseline", registered == baseline),
            ]
        }
        let rows = audit.records()
        assertions += [
            .init("abandoned CONNECT and SOCKS tunnels each settle once (#434)",
                  rows.count == tunnels * 2 && Set(rows.map(\.id)).count == tunnels * 2 &&
                  rows.filter { $0.scheme == .connect }.count == tunnels && rows.filter { $0.scheme == .socks5 }.count == tunnels),
            .init("audit records a client failure at the dialed endpoint for every abandoned tunnel (#434)",
                  rows.allSatisfy { $0.outcome == .failure(reason: "client") && $0.chosenUpstream == "127.0.0.1:\(upstream.port)" }),
        ]
        let recorded = outcomes.withLockedValue { $0 }
        notes.append("http outcomes=\(recorded.count)")
        assertions.append(.init("http: each abandoned tunnel counted as a client failure", recorded == Array(repeating: .failed(.client), count: tunnels)))
        await server.stop()

        return ScenarioResult(
            name: name, clientCount: tunnels * 2, clientsOpened: tunnels * 2, clientsWithFirstByte: 0,
            clientsClosedEarly: tunnels * 2, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }

    /// Polls a condition; the deadline only keeps a regression from hanging pm-sim.
    @RuntimeActor
    private static func waitUntil(_ condition: @RuntimeActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Reads each CONNECT head and holds its 200 until `releaseConnects()`.
private final class HeldConnectUpstream: @unchecked Sendable {
    private var channel: Channel?
    private let held = NIOLockedValueBox<[Channel]>([])

    var port: Int { channel?.localAddress?.port ?? 0 }
    var heldCount: Int { held.withLockedValue { $0.count } }
    /// Connections that sent a CONNECT and are still open.
    var openCount: Int { held.withLockedValue { $0.filter(\.isActive).count } }

    func start(group: EventLoopGroup) async throws {
        let held = self.held
        channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                return child.pipeline.addHandler(HeadReader(held: held))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    /// Forgets the connections of an earlier round; call once they are closed.
    func reset() {
        held.withLockedValue { $0.removeAll() }
    }

    func releaseConnects() {
        for child in held.withLockedValue({ $0 }) {
            child.writeAndFlush(child.allocator.buffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n"), promise: nil)
        }
    }

    func stop() {
        for child in held.withLockedValue({ $0 }) { child.close(promise: nil) }
        channel?.close(promise: nil)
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
