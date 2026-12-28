// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOPosix

package final class TransparentTCPProxy: @unchecked Sendable {
    private let group: EventLoopGroup
    private let connectCoordinator: CONNECTCoordinator
    private let connectionPool: ConnectionPool
    private let logger: any LogSink
    private let originResolver: any OriginResolving
    private let directModeProvider: @Sendable () -> DirectModeCause
    private let strictModeProvider: @Sendable () -> Bool
    private let gatewayModeProvider: @Sendable () -> Bool
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let tunnelFailureReporter: TunnelFailureReporter
    /// Admits intercepted clients under `inboundConnectionMaxLimit`, as the
    /// HTTP and SOCKS listeners do, so their sockets cannot exhaust the
    /// runtime's transition registry (#156). Without a config (tools,
    /// tests) every client is admitted.
    private let configProvider: (@Sendable () -> ProxyConfig)?
    private let inboundBudget = InboundConnectionBudget()
    private var listener: Channel?

    package private(set) var listeningPort: Int?

    /// `directModeProvider` and `strictModeProvider` have no defaults on
    /// purpose. This listener is the *only* path its clients have to the
    /// origin — DNS handed them a loopback address — so a call site that
    /// forgets to wire routing state silently black-holes every intercepted
    /// connection the moment the upstream pool becomes unreachable.
    package init(
        group: EventLoopGroup,
        connectCoordinator: CONNECTCoordinator,
        connectionPool: ConnectionPool,
        logger: any LogSink,
        originResolver: any OriginResolving,
        directModeProvider: @escaping @Sendable () -> DirectModeCause,
        strictModeProvider: @escaping @Sendable () -> Bool,
        gatewayModeProvider: @escaping @Sendable () -> Bool = { false },
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        configProvider: (@Sendable () -> ProxyConfig)? = nil
    ) {
        self.configProvider = configProvider
        self.group = group
        self.connectCoordinator = connectCoordinator
        self.connectionPool = connectionPool
        self.logger = logger
        self.originResolver = originResolver
        self.directModeProvider = directModeProvider
        self.strictModeProvider = strictModeProvider
        self.gatewayModeProvider = gatewayModeProvider
        self.eventSink = eventSink
        self.tunnelFailureReporter = TunnelFailureReporter(logger: logger, eventSink: eventSink)
    }

    package func start(host: String, port: Int) async throws {
        let coordinator = connectCoordinator
        let pool = connectionPool
        let log = logger
        let resolver = originResolver
        let directModeProvider = directModeProvider
        let strictModeProvider = strictModeProvider
        let gatewayModeProvider = gatewayModeProvider
        let eventSink = eventSink
        let tunnelFailureReporter = tunnelFailureReporter
        let configProvider = configProvider
        let inboundBudget = inboundBudget
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpNoDelay, value: 1)
            .childChannelInitializer { channel in
                if let configProvider, !inboundBudget.admit(
                    channel, protocolName: "transparent", config: configProvider(),
                    logger: log, eventSink: eventSink
                ) {
                    return channel.close().flatMap { channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                }
                return channel.pipeline.addHandler(building: {
                    SNIInterceptHandler(
                        connectTunnel: { target, client in
                            coordinator.connectUpstreamTunnel(target: target, on: client.eventLoop, whileNeeded: { client.isActive })
                        },
                        connectionPool: pool,
                        logger: log,
                        originResolver: resolver,
                        directModeProvider: directModeProvider,
                        strictModeProvider: strictModeProvider,
                        gatewayModeProvider: gatewayModeProvider,
                        eventSink: eventSink,
                        tunnelFailureReporter: tunnelFailureReporter
                    )
                })
            }
        let ch = try await bootstrap.bind(host: host, port: port).get()
        listener = ch
        let actualPort = ch.localAddress?.port ?? port
        listeningPort = actualPort
        logger.log(
            .notice,
            "Transparent TCP proxy listening on \(host):\(actualPort).",
            category: .proxy
        )
    }

    package func stop() async {
        if let ch = listener {
            _ = try? await ch.close().get()
        }
        listener = nil
        listeningPort = nil
        logger.log(.notice, "Transparent TCP proxy stopped.", category: .proxy)
    }
}

// MARK: - SNI Extraction + Tunnel Establishment

final class SNIInterceptHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias Tunnel = (channel: Channel, endpoint: String, authMethod: String?)

    // Stopping autoRead does not interrupt NIO's current read burst. Allow its four 64 KiB reads
    // beyond the pause threshold, without increasing the amount inspected for SNI (#436).
    static let maxPendingBytes = SNIParser.maxPeekBytes + 4 * 65_536
    private static let handshakeTimeoutSeconds: Int64 = 10

    private enum Phase {
        case peeking
        case connecting
        case handingOff(Channel, TunnelRelayDiagnostics)
        case closed
    }

    private let connectTunnel: (String, Channel) -> EventLoopFuture<Tunnel>
    private let connectOrigin: (SocketAddress, EventLoop) -> EventLoopFuture<Channel>
    private let connectionPool: ConnectionPool
    private let logger: any LogSink
    private let originResolver: any OriginResolving
    private let directModeProvider: @Sendable () -> DirectModeCause
    private let strictModeProvider: @Sendable () -> Bool
    private let gatewayModeProvider: @Sendable () -> Bool
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let tunnelFailureReporter: TunnelFailureReporter
    private var phase = Phase.peeking
    private var hello = SNIParser()
    private var accumulated = ByteBuffer()
    private var paused = false
    private var deadline: Scheduled<Void>?

    init(
        connectTunnel: @escaping (String, Channel) -> EventLoopFuture<Tunnel>,
        connectOrigin: @escaping (SocketAddress, EventLoop) -> EventLoopFuture<Channel> = { address, loop in
            ClientBootstrap(group: loop)
                .channelOption(ChannelOptions.tcpNoDelay, value: 1)
                .connect(to: address)
        },
        connectionPool: ConnectionPool,
        logger: any LogSink,
        originResolver: any OriginResolving,
        directModeProvider: @escaping @Sendable () -> DirectModeCause,
        strictModeProvider: @escaping @Sendable () -> Bool,
        gatewayModeProvider: @escaping @Sendable () -> Bool,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        tunnelFailureReporter: TunnelFailureReporter
    ) {
        self.connectTunnel = connectTunnel
        self.connectOrigin = connectOrigin
        self.connectionPool = connectionPool
        self.logger = logger
        self.originResolver = originResolver
        self.directModeProvider = directModeProvider
        self.strictModeProvider = strictModeProvider
        self.gatewayModeProvider = gatewayModeProvider
        self.eventSink = eventSink
        self.tunnelFailureReporter = tunnelFailureReporter
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let bound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        deadline = context.eventLoop.scheduleTask(in: .seconds(Self.handshakeTimeoutSeconds)) {
            let (handler, context) = bound.value
            guard case .peeking = handler.phase, context.channel.isActive else { return }
            handler.logger.log(.warning, "Transparent proxy: SNI extraction timed out.", category: .proxy)
            handler.close(context)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .closed = phase { return }
        var buffer = unwrapInboundIn(data)
        guard buffer.readableBytes <= Self.maxPendingBytes - accumulated.readableBytes else {
            return rejectBuffer(context, limit: Self.maxPendingBytes)
        }
        accumulated.writeBuffer(&buffer)

        // Own every read until both relay halves are in place, including a read delivered after
        // autoRead was turned off or while a failed CONNECT is falling back to DIRECT.
        guard case .peeking = phase else {
            pauseIfNeeded(context)
            return
        }
        guard let host = hello.serverName(in: accumulated) else {
            if accumulated.readableBytes >= SNIParser.maxPeekBytes {
                rejectBuffer(context, limit: SNIParser.maxPeekBytes)
            }
            return
        }
        if MetadataBlocklist.isBlocked(host: host, gatewayMode: gatewayModeProvider()) {
            logger.log(.warning, "Transparent proxy: blocked SNI \(host) (metadata/loopback protection).", category: .proxy)
            return close(context)
        }

        deadline?.cancel()
        deadline = nil
        phase = .connecting
        pauseIfNeeded(context)
        guard isConnecting(context) else { return }
        let cause = directModeProvider()
        let target = "\(host):443"
        if cause.routesClientTrafficDirectly {
            logger.log(.info, "Transparent proxy: relaying directly to \(target) (direct mode: \(cause.rawValue)).", category: .proxy)
            relayDirect(context: context, host: host, cause: cause)
            return
        }

        logger.log(.info, "Transparent proxy: tunneling to \(target).", category: .proxy)
        connectTunnel(target, context.channel).hop(to: context.eventLoop).assumeIsolated().whenComplete { [self] result in
            switch result {
            case .success(let tunnel):
                tunnel.channel.assertDialed(on: context.eventLoop)
                guard isConnecting(context) else {
                    connectionPool.removeDedicatedTunnelByChannel(tunnel.channel)
                    tunnel.channel.close(promise: nil)
                    return
                }
                logger.log(.info, "Transparent proxy: tunnel established for \(host) via \(tunnel.endpoint).", category: .proxy)
                attachRelay(context: context, upstreamChannel: tunnel.channel, target: target, endpoint: tunnel.endpoint)
            case .failure(let error):
                guard isConnecting(context) else { return }
                if HTTPProxyHandler.isLocalRefusal(error) { return close(context) }

                // VPN state can change while CONNECT is in flight. Apply the same strict-mode
                // policy as the HTTP listener to the cause at the time of failure.
                let current = directModeProvider()
                guard HTTPProxyHandler.directFallbackAllowed(strictMode: strictModeProvider(), cause: current) else {
                    emitEvent("transparent_proxy.blocked", detail: "host=\(host) cause=\(current.rawValue) reason=strict_mode")
                    logger.log(.error, "Transparent proxy: CONNECT to \(target) failed — \(error.displayDescription)", category: .proxy)
                    return close(context)
                }
                emitEvent("transparent_proxy.direct_fallback", detail: "host=\(host) cause=\(current.rawValue)")
                logger.log(.warning, "Transparent proxy: CONNECT to \(target) failed (\(error.displayDescription)) — falling back to direct.", category: .proxy)
                relayDirect(context: context, host: host, cause: current)
            }
        }
    }

    private func isConnecting(_ context: ChannelHandlerContext) -> Bool {
        guard case .connecting = phase else { return false }
        return context.channel.isActive
    }

    private func rejectBuffer(_ context: ChannelHandlerContext, limit: Int) {
        let event = RuntimeEvent(kind: .connection, event: "transparent_proxy.buffer_limit", detail: "limit=\(limit) held=\(accumulated.readableBytes)")
        eventSink?(event)
        logger.log(.warning, "\(event.event) \(event.detail ?? "") — closing before relay setup.", category: .proxy)
        close(context)
    }

    private func pauseIfNeeded(_ context: ChannelHandlerContext) {
        guard !paused, accumulated.readableBytes >= SNIParser.maxPeekBytes else { return }
        paused = true
        context.channel.setOption(ChannelOptions.autoRead, value: false)
            .hop(to: context.eventLoop).assumeIsolated().whenFailure { [self] error in
                guard isConnecting(context) else { return }
                errorCaught(context: context, error: error)
            }
    }

    /// The system resolver would send an intercepted name back to this listener. Resolve the real
    /// origin on the configured path, and recheck the client before starting a new socket (#436).
    private func relayDirect(context: ChannelHandlerContext, host: String, cause: DirectModeCause) {
        let loop = context.eventLoop
        let started = DispatchTime.now().uptimeNanoseconds
        originResolver.resolveOrigin(host: host, port: 443, on: loop)
            .hop(to: loop).assumeIsolated()
            .flatMap { [self] address -> EventLoopFuture<Channel> in
                guard isConnecting(context) else { return loop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                return connectOrigin(address, loop)
            }
            .flatMapThrowing { [self] origin in
                try connectionPool.socketRegistry.register(origin, route: .direct, target: "\(host):443")
                return origin
            }
            .whenComplete { [self] result in
                switch result {
                case .success(let origin):
                    origin.assertDialed(on: loop)
                    guard isConnecting(context) else {
                        origin.close(promise: nil)
                        return
                    }
                    logger.log(.info, "Transparent proxy: direct relay established for \(host).", category: .proxy)
                    attachRelay(context: context, upstreamChannel: origin, target: "\(host):443", endpoint: nil)
                case .failure(let error):
                    guard isConnecting(context) else { return }
                    if HTTPProxyHandler.isLocalRefusal(error) { return close(context) }
                    let event = emitEvent(
                        "transparent_proxy.direct_failed",
                        detail: "host=\(host) started_cause=\(cause.rawValue) current_cause=\(directModeProvider().rawValue) dial_ms=\((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) error=\(error.displayDescription)"
                    )
                    // A DoH race with no reachable route is expected during an outage.
                    var level: LogLevel = .error
                    if case .unresolved? = error as? OriginResolverError { level = .warning }
                    logger.log(level, "Transparent proxy: direct relay failed — \(event.detail ?? "")", category: .proxy)
                    close(context)
                }
            }
    }

    /// Emits a `.routing` event for a transparent-proxy decision that departs
    /// from configured policy: a strict-mode block, a fallback to direct after
    /// an upstream failure, or a direct relay that could not be established.
    ///
    /// Steady-state decisions are deliberately *not* evented. Both the plain
    /// upstream tunnel and the direct relay taken under an already-established
    /// `cause.routesClientTrafficDirectly` happen once per intercepted
    /// connection, and `RuntimeEventLog` is a fixed 512-entry ring: a browser
    /// opening a few hundred TLS connections would evict every lifecycle,
    /// health, and VPN event in the buffer. The transition into direct mode is
    /// already evented once, at its source, as `direct_mode.entered` with the
    /// same cause — so per-connection copies add no signal. This mirrors
    /// `auth.handshake_rejected` and `upstream.circuit_opened`, which event the
    /// exceptional outcome rather than the successful one.
    @discardableResult
    private func emitEvent(_ name: String, detail: String) -> RuntimeEvent {
        let event = RuntimeEvent(kind: .routing, event: name, detail: detail)
        eventSink?(event)
        return event
    }

    private func finish() {
        phase = .closed
        deadline?.cancel()
        deadline = nil
        accumulated = ByteBuffer()
        hello = SNIParser()
    }

    private func close(_ context: ChannelHandlerContext) {
        finish()
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.log(.warning, "Transparent proxy: client error — \(error.displayDescription)", category: .proxy)
        close(context)
    }

    /// The interceptor stays ahead of the client relay until the remote relay is ready too.
    /// A CONNECT tunnel also has server-first bytes held by its handshake handler (#55).
    private func attachRelay(
        context: ChannelHandlerContext, upstreamChannel: Channel, target: String, endpoint: String?
    ) {
        let client = context.channel
        let diagnostics = TunnelRelayDiagnostics(
            target: target, transport: "transparent", route: endpoint == nil ? "direct" : "upstream", upstream: endpoint,
            causeProvider: directModeProvider, reporter: tunnelFailureReporter
        )
        let pool = connectionPool
        let retire: @Sendable () -> Void = {
            if endpoint != nil { pool.removeDedicatedTunnelByChannel(upstreamChannel) }
        }
        let abort: @Sendable (Error, TunnelRelayDiagnostics.Side) -> Void = { error, side in
            diagnostics.failed(error, on: side, operation: .setup)
            retire()
            client.close(promise: nil)
            upstreamChannel.close(promise: nil)
        }
        do {
            try client.pipeline.syncOperations.addHandler(makeTunnelRelay(peer: upstreamChannel, diagnostics: diagnostics, side: .client))
        } catch {
            return abort(error, .client)
        }
        guard upstreamChannel.isActive else { return abort(ChannelError.ioOnClosedChannel, .remote) }
        let relay = makeTunnelRelay(peer: client, diagnostics: diagnostics, side: .remote, onClose: retire)
        let attached = endpoint == nil
            ? upstreamChannel.pipeline.addHandler(relay)
            : CONNECTCoordinator.attachRelay(relay, toUpstreamTunnel: upstreamChannel)
        attached.hop(to: context.eventLoop).assumeIsolated().whenComplete { [self] result in
            switch result {
            case .success:
                guard isConnecting(context) else {
                    retire()
                    upstreamChannel.close(promise: nil)
                    return
                }
                phase = .handingOff(upstreamChannel, diagnostics)
                context.pipeline.syncOperations.removeHandler(self).whenFailure { abort($0, .client) }
            case .failure(let error):
                abort(error, .remote)
            }
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        defer { finish() }
        guard case .handingOff(let remote, let diagnostics) = phase,
              context.channel.isActive, remote.isActive else { return }
        // Removal and replay run in the same event-loop turn, before the next socket read.
        context.fireChannelRead(NIOAny(accumulated))
        context.fireChannelReadComplete()
        // The relay owns resumption if the replay itself filled the remote's write queue.
        let client = context.channel
        if paused && client.isActive && remote.isWritable {
            client.setOption(ChannelOptions.autoRead, value: true).whenFailure { error in
                diagnostics.failed(error, on: .client, operation: .flowControl)
                client.close(promise: nil)
                remote.close(promise: nil)
            }
        }
    }
}

// MARK: - TLS ClientHello SNI Parser

package struct SNIParser {
    static let maxPeekBytes = 65_536
    private var nextRecord = 0
    private var handshake: [UInt8] = []
    private var finished = false

    package static func extractSNI(from buffer: ByteBuffer) -> String? {
        var parser = SNIParser()
        return parser.serverName(in: buffer)
    }

    package static func extractSNI(from bytes: [UInt8]) -> String? {
        extractSNI(from: ByteBuffer(bytes: bytes.prefix(maxPeekBytes)))
    }

    /// TCP reads can divide a record anywhere, and TLS records can divide even the handshake header
    /// (RFC 8446 §5.1). Visit each complete record once. The caller keeps the wire bytes for the relay.
    mutating func serverName(in buffer: ByteBuffer) -> String? {
        guard !finished else { return nil }
        let wire = buffer.readableBytesView.prefix(Self.maxPeekBytes)
        while nextRecord + 5 <= wire.count {
            let start = wire.startIndex + nextRecord
            let length = Int(wire[start + 3]) << 8 | Int(wire[start + 4])
            guard wire[start] == 0x16, wire[start + 1] == 3, (1...4).contains(wire[start + 2]),
                  length > 0, nextRecord + 5 + length <= wire.count else { return nil }
            handshake.append(contentsOf: wire[(start + 5)..<(start + 5 + length)])
            nextRecord += 5 + length
            guard handshake.count >= 4 else { continue }
            let size = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
            guard handshake.count >= 4 + size else { continue }
            finished = true
            defer { handshake.removeAll() }
            guard handshake[0] == 0x01 else { return nil }
            return Self.parseClientHello(handshake, end: 4 + size)
        }
        return nil
    }

    private static func parseClientHello(_ bytes: [UInt8], end handshakeEnd: Int) -> String? {
        var offset = 4 + 2 + 32 // Handshake header, legacy version, random.

        guard offset < handshakeEnd else { return nil }
        let sessionIDLen = Int(bytes[offset])
        offset += 1 + sessionIDLen
        guard offset + 2 <= handshakeEnd else { return nil }

        let cipherSuitesLen = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        offset += 2 + cipherSuitesLen
        guard offset < handshakeEnd else { return nil }

        let compressionLen = Int(bytes[offset])
        offset += 1 + compressionLen
        guard offset + 2 <= handshakeEnd else { return nil }

        let extensionsLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        offset += 2
        let extensionsEnd = min(offset + extensionsLength, handshakeEnd)

        while offset + 4 <= extensionsEnd {
            let extType = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let extLength = (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            guard offset + extLength <= extensionsEnd else { return nil }

            if extType == 0x0000 {
                return parseServerNameList(bytes, at: offset, length: extLength)
            }

            offset += extLength
        }

        return nil
    }

    private static func parseServerNameList(_ bytes: [UInt8], at start: Int, length: Int) -> String? {
        guard length >= 2 else { return nil }
        var offset = start
        let listEnd = start + length

        let listLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
        offset += 2
        let listBound = min(offset + listLength, listEnd)

        while offset + 3 <= listBound {
            let nameType = bytes[offset]
            offset += 1
            let nameLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
            offset += 2
            guard offset + nameLength <= listBound else { return nil }

            if nameType == 0x00, nameLength > 0, nameLength <= 253 {
                let nameBytes = Array(bytes[offset..<offset + nameLength])
                guard let hostname = String(bytes: nameBytes, encoding: .utf8) else { return nil }
                let lower = hostname.lowercased()
                guard isValidHostname(lower) else { return nil }
                return lower
            }

            offset += nameLength
        }

        return nil
    }

    /// Deliberately *not* `DomainNameSyntax`, and deliberately stricter.
    ///
    /// This runs on an SNI value parsed out of untrusted wire bytes, where the
    /// question is not "is this a legal domain name" but "is this plausibly the
    /// hostname a TLS client meant to reach". RFC 6066 §3 says the SNI
    /// `HostName` is a DNS hostname, so RFC 952 / RFC 1123 LDH is the right
    /// grammar here even though it is the wrong one for a resolver domain: no
    /// underscore, and at least two labels, because a single-label SNI is not
    /// something a real client sends and accepting it widens what an attacker
    /// can steer this proxy at. AGENTS.md carries a standing rule against
    /// weakening this to a whole-string check; a property test backs it.
    private static func isValidHostname(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            for char in label {
                guard char.isASCII, (char.isLetter || char.isNumber || char == "-") else {
                    return false
                }
            }
        }
        return true
    }
}
