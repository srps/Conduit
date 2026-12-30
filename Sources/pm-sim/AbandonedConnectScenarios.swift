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
            var clients: [Channel] = []
            for index in 0..<tunnels {
                let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
                let host = "origin-\(index).example"
                try await client.writeAndFlush(ByteBuffer(bytes: connectRequest(leg, host: host))).get()
                clients.append(client)
            }
            // A client that leaves sooner has no CONNECT written for it (#310).
            try await waitUntil { upstream.heldCount == tunnels }
            clients.forEach { $0.close(promise: nil) }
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

    /// `pm-sim connect-abandoned-no-retry` (#310): the client leaves while the first of two upstreams holds its CONNECT, which that
    /// upstream then refuses. The other upstream must not be asked, because each ask costs it a sign-in. A client that stays follows
    /// each one that left: it does reach the other upstream, and by then a retry for the first would have arrived too.
    @RuntimeActor
    static func noRetry(verbose: Bool) async throws -> ScenarioResult {
        let started = Date(), group = MultiThreadedEventLoopGroup.singleton
        let logger = ConsoleLogSink(minLevel: verbose ? .debug : .error)
        let upstreams = [HeldConnectUpstream(), HeldConnectUpstream()]
        for upstream in upstreams {
            ScenarioCleanup.register { upstream.stop() }
            try await upstream.start(group: group)
        }
        var config = GenericDefaults.shared.makeConfig()
        config.localHost = "127.0.0.1"
        config.localPort = 0
        config.socksEnabled = true
        config.socksPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.noProxyHosts = []
        config.forceProxyHosts = []
        config.upstreams = upstreams.enumerated().map { index, upstream in
            UpstreamProxy(name: "u\(index)", host: "127.0.0.1", port: upstream.port, priority: index)
        }
        let fixed = config

        let server = LocalProxyServer(
            logger: logger, configProvider: { fixed }, directModeProvider: { (false, .none) },
            authenticatorProvider: { _ in MockAuthenticator() },
            directConnectDetector: DirectConnectDetector(group: group, logger: DiscardingLogSink()),
            pacRoutingEngine: nil, onConnectionOpened: { _ in }, onConnectionClosed: { _ in }, onRequestCompleted: { _, _ in }
        )
        try await server.start()
        ScenarioCleanup.register { await server.stop() }

        let pool = ConnectionPool(
            group: group, logger: logger, configProvider: { fixed }, authenticatorProvider: { _ in MockAuthenticator() }
        )
        ScenarioCleanup.register { pool.closeAll() }
        let coordinator = CONNECTCoordinator(pool: pool, authenticatorProvider: { _ in MockAuthenticator() }, logger: logger)
        let forwarder = TunnelForwarder(
            group: group, connectCoordinator: coordinator, connectionPool: pool, logger: logger, dnsResponderPort: 0
        )
        ScenarioCleanup.register { await forwarder.stop() }
        let tunnelClients = NIOLockedValueBox(0)
        forwarder.sessionTracker.onChange = { open in tunnelClients.withLockedValue { $0 = open } }
        let stories = ["leaves", "stays"]
        let tunnels = await forwarder.start(
            tunnels: stories.map { TunnelDefinition(localPort: 0, remoteHost: "tunnel-\($0).example", remotePort: 443, proxied: true) },
            listenHost: "127.0.0.1"
        )
        guard let httpPort = server.listeningPort, let socksPort = server.socksListeningPort, tunnels.boundPorts.count == 2 else {
            throw Failure(message: "HTTP, SOCKS or tunnel listener missing")
        }

        var assertions: [ScenarioAssertion] = []
        for (leg, ports) in [("http", [httpPort, httpPort]), ("socks5", [socksPort, socksPort]), ("tunnel", tunnels.boundPorts)] {
            for (story, port) in zip(stories, ports) {
                let host = "\(leg)-\(story).example"
                func asked() -> [Int] { upstreams.map { $0.connects(to: host) } }
                let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
                if leg != "tunnel" { try await client.writeAndFlush(ByteBuffer(bytes: connectRequest(leg, host: host))).get() }
                try await waitUntil { asked().reduce(0, +) == 1 }
                assertions.append(.init("\(host): one upstream holds the CONNECT", asked().reduce(0, +) == 1))
                if story == "leaves" {
                    try await client.close().get()
                    try await waitUntil { server.inboundConnectionCount == 0 && tunnelClients.withLockedValue { $0 } == 0 }
                    assertions.append(.init("\(host): the proxy saw the client leave",
                                            server.inboundConnectionCount == 0 && tunnelClients.withLockedValue { $0 } == 0))
                    upstreams.forEach { $0.releaseConnects(with: HeldConnectUpstream.refusal) }
                } else {
                    upstreams.forEach { $0.releaseConnects(with: HeldConnectUpstream.refusal) }
                    try await waitUntil { asked() == [1, 1] }
                    assertions.append(.init("\(host): the other upstream is asked", asked() == [1, 1]))
                    upstreams.forEach { $0.releaseConnects(with: HeldConnectUpstream.refusal) }
                    client.close(promise: nil)
                }
            }
            let abandoned = upstreams.map { $0.connects(to: "\(leg)-leaves.example") }
            assertions.append(.init("\(leg): no other upstream is asked for the client that left (\(abandoned))", abandoned.reduce(0, +) == 1))
        }
        await forwarder.stop()
        await server.stop()

        return ScenarioResult(
            name: "connect-abandoned-no-retry", clientCount: 6, clientsOpened: 6, clientsWithFirstByte: 0, clientsClosedEarly: 3,
            totalBytes: 0, durationSeconds: Date().timeIntervalSince(started), aggregateMBps: 0, minBytes: 0, maxBytes: 0,
            medianBytes: 0, assertions: assertions, notes: []
        )
    }

    private static func connectRequest(_ leg: String, host: String) -> [UInt8] {
        leg == "http"
            ? Array("CONNECT \(host):443 HTTP/1.1\r\nHost: \(host):443\r\n\r\n".utf8)
            : [0x05, 0x01, 0x00, 0x05, 0x01, 0x00, 0x03, UInt8(host.utf8.count)] + Array(host.utf8) + [0x01, 0xbb]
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

/// Reads each CONNECT head and holds its reply until `releaseConnects()`.
private final class HeldConnectUpstream: @unchecked Sendable {
    static let refusal = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n"

    private var channel: Channel?
    private let held = NIOLockedValueBox<[(channel: Channel, head: String)]>([])

    var port: Int { channel?.localAddress?.port ?? 0 }
    var heldCount: Int { held.withLockedValue { $0.count } }
    /// Connections that sent a CONNECT and are still open.
    var openCount: Int { held.withLockedValue { $0.filter { $0.channel.isActive }.count } }

    func connects(to host: String) -> Int { held.withLockedValue { $0.count { $0.head.hasPrefix("CONNECT \(host):") } } }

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

    /// A connection that is already answered and closed ignores the write.
    func releaseConnects(with reply: String = "HTTP/1.1 200 Connection Established\r\n\r\n") {
        for (child, _) in held.withLockedValue({ $0 }) {
            child.writeAndFlush(child.allocator.buffer(string: reply), promise: nil)
        }
    }

    func stop() {
        for (child, _) in held.withLockedValue({ $0 }) { child.close(promise: nil) }
        channel?.close(promise: nil)
    }

    private final class HeadReader: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let held: NIOLockedValueBox<[(channel: Channel, head: String)]>
        private var text = ""

        init(held: NIOLockedValueBox<[(channel: Channel, head: String)]>) { self.held = held }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = unwrapInboundIn(data)
            guard !text.contains("\r\n\r\n") else { return }
            text += buffer.readString(length: buffer.readableBytes) ?? ""
            if text.contains("\r\n\r\n") { held.withLockedValue { $0.append((context.channel, text)) } }
        }
    }
}
