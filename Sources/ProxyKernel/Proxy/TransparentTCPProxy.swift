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
                return channel.pipeline.addHandler(
                    SNIInterceptHandler(
                        connectCoordinator: coordinator,
                        connectionPool: pool,
                        logger: log,
                        originResolver: resolver,
                        directModeProvider: directModeProvider,
                        strictModeProvider: strictModeProvider,
                        gatewayModeProvider: gatewayModeProvider,
                        eventSink: eventSink,
                        tunnelFailureReporter: tunnelFailureReporter
                    )
                )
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

final class SNIInterceptHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private static let handshakeTimeoutSeconds: Int64 = 10

    private let connectCoordinator: CONNECTCoordinator
    private let connectionPool: ConnectionPool
    private let logger: any LogSink
    private let originResolver: any OriginResolving
    private let directModeProvider: @Sendable () -> DirectModeCause
    private let strictModeProvider: @Sendable () -> Bool
    private let gatewayModeProvider: @Sendable () -> Bool
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private var accumulated = ByteBuffer()
    private var hello = SNIParser()
    private let tunnelFailureReporter: TunnelFailureReporter
    private var resolved = false
    private var clientGone = false

    init(
        connectCoordinator: CONNECTCoordinator,
        connectionPool: ConnectionPool,
        logger: any LogSink,
        originResolver: any OriginResolving,
        directModeProvider: @escaping @Sendable () -> DirectModeCause,
        strictModeProvider: @escaping @Sendable () -> Bool,
        gatewayModeProvider: @escaping @Sendable () -> Bool,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        tunnelFailureReporter: TunnelFailureReporter
    ) {
        self.connectCoordinator = connectCoordinator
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
        nonisolated(unsafe) let ctx = context
        ctx.eventLoop.scheduleTask(in: .seconds(Self.handshakeTimeoutSeconds)) { [weak self] in
            // `clientGone` too: the 30 s relay-liveness probe connects and closes
            // without a handshake, and a real client can vanish the same way. The
            // deadline outliving the connection is not a timeout worth reporting.
            guard let self, !self.resolved, !self.clientGone else { return }
            self.logger.log(.warning, "Transparent proxy: SNI extraction timed out.", category: .proxy)
            ctx.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !resolved else {
            context.fireChannelRead(data)
            return
        }

        var buf = unwrapInboundIn(data)
        accumulated.writeBuffer(&buf)

        if accumulated.readableBytes > SNIParser.maxPeekBytes {
            logger.log(.warning, "Transparent proxy: exceeded peek buffer without valid ClientHello, closing.", category: .proxy)
            context.close(promise: nil)
            return
        }

        guard let sniHost = hello.serverName(in: accumulated) else {
            return
        }

        if MetadataBlocklist.isBlocked(host: sniHost, gatewayMode: gatewayModeProvider()) {
            logger.log(.warning, "Transparent proxy: blocked SNI \(sniHost) (metadata/loopback protection).", category: .proxy)
            context.close(promise: nil)
            return
        }

        resolved = true
        let bufferedData = accumulated
        accumulated = ByteBuffer()
        let target = "\(sniHost):443"
        let cause = directModeProvider()

        nonisolated(unsafe) let ctx = context

        // An intercepted client cannot route around us: its DNS answer is our
        // own listener. So when the orchestrator has declared direct routing —
        // VPN down, no upstreams configured — the upstream pool is not merely
        // slower, it is unreachable, and dialing it strands the connection.
        // Skip straight to the origin, exactly as `LocalProxyServer` does for
        // proxy-aware clients on the same cause.
        guard !cause.routesClientTrafficDirectly else {
            logger.log(
                .info,
                "Transparent proxy: SNI=\(sniHost), relaying directly to \(target) (direct mode: \(cause.rawValue)).",
                category: .proxy
            )
            relayDirect(context: ctx, host: sniHost, initialData: bufferedData)
            return
        }

        logger.log(.info, "Transparent proxy: SNI=\(sniHost), tunneling to \(target).", category: .proxy)

        connectCoordinator.connectUpstreamTunnel(target: target, on: ctx.eventLoop)
            .hop(to: ctx.eventLoop)
            .whenComplete { [self] result in
                switch result {
                case .success(let (upstreamChannel, endpoint, _)):
                    upstreamChannel.assertDialed(on: ctx.eventLoop)
                    if self.clientGone {
                        self.connectionPool.removeDedicatedTunnelByChannel(upstreamChannel)
                        upstreamChannel.close(mode: .all, promise: nil)
                        return
                    }
                    // `.info`: one line per intercepted connection floods the file at `.notice`.
                    self.logger.log(.info, "Transparent proxy: tunnel established for \(sniHost) via \(endpoint).", category: .proxy)
                    self.attachRelay(
                        context: ctx,
                        upstreamChannel: upstreamChannel,
                        initialData: bufferedData,
                        pooledTunnel: true,
                        target: target, endpoint: endpoint
                    )

                case .failure(let error) where HTTPProxyHandler.isLocalRefusal(error):
                    // A VPN transition removed the dial's path (or the
                    // registry is full); reported where decided. The client
                    // reconnects along the new routing.
                    ctx.close(promise: nil)

                case .failure(let error):
                    // Re-read the cause rather than reuse the one sampled before
                    // the dial. The dial is asynchronous and the VPN can drop
                    // while it is in flight — which is exactly when it fails.
                    // Judging that failure against the stale pre-dial cause
                    // would close a connection the now-current `.vpnDisconnected`
                    // state sanctions for direct routing, resurrecting this
                    // bug inside a narrow window. `HTTPProxyHandler` reads the
                    // mode at fallback time for the same reason.
                    let currentCause = self.directModeProvider()

                    // Same predicate `HTTPProxyHandler` applies after a failed
                    // proxy exchange, so both listeners honour one strict-mode
                    // contract: a strict profile never silently bypasses the
                    // corporate proxy just because it happens to be down.
                    guard HTTPProxyHandler.directFallbackAllowed(strictMode: self.strictModeProvider(), cause: currentCause) else {
                        self.emitEvent(
                            "transparent_proxy.blocked",
                            detail: "host=\(sniHost) cause=\(currentCause.rawValue) reason=strict_mode"
                        )
                        self.logger.log(
                            .error,
                            "Transparent proxy: CONNECT to \(target) failed — \(error.displayDescription)",
                            category: .proxy
                        )
                        ctx.close(promise: nil)
                        return
                    }
                    self.emitEvent(
                        "transparent_proxy.direct_fallback",
                        detail: "host=\(sniHost) cause=\(currentCause.rawValue)"
                    )
                    self.logger.log(
                        .warning,
                        "Transparent proxy: CONNECT to \(target) failed (\(error.displayDescription)) — falling back to direct.",
                        category: .proxy
                    )
                    self.relayDirect(context: ctx, host: sniHost, initialData: bufferedData)
                }
            }
    }

    /// Dial the origin ourselves and splice the client onto it.
    ///
    /// Resolution goes through `originResolver`, never the system resolver: the
    /// hostname we just read out of the ClientHello is one we taught macOS to
    /// resolve to this very listener, so `getaddrinfo` would loop us back onto
    /// ourselves. See `OriginResolving`.
    ///
    /// The client's TLS session terminates at the origin — we only move bytes,
    /// so its certificate validation is unaffected by the detour.
    private func relayDirect(context: ChannelHandlerContext, host: String, initialData: ByteBuffer) {
        // Every use is on the context's event loop.
        nonisolated(unsafe) let ctx = context
        let eventLoop = ctx.eventLoop
        let started = DispatchTime.now().uptimeNanoseconds
        let startedCause = directModeProvider()
        let sockets = connectCoordinator.socketRegistry
        originResolver.resolveOrigin(host: host, port: 443, on: eventLoop)
            .flatMap { address -> EventLoopFuture<Channel> in
                ClientBootstrap(group: eventLoop)
                    .channelOption(ChannelOptions.tcpNoDelay, value: 1)
                    .connect(to: address)
            }
            .flatMapThrowing { (originChannel: Channel) -> Channel in
                try sockets.register(originChannel, route: .direct, target: "\(host):443")
                return originChannel
            }
            .hop(to: eventLoop)
            .whenComplete { [self] result in
                switch result {
                case .success(let originChannel):
                    originChannel.assertDialed(on: eventLoop)
                    if self.clientGone {
                        originChannel.close(mode: .all, promise: nil)
                        return
                    }
                    self.logger.log(
                        .info,
                        "Transparent proxy: direct relay established for \(host).",
                        category: .proxy
                    )
                    self.attachRelay(
                        context: ctx,
                        upstreamChannel: originChannel,
                        initialData: initialData,
                        pooledTunnel: false,
                        target: "\(host):443", endpoint: nil
                    )

                case .failure(let error) where HTTPProxyHandler.isLocalRefusal(error):
                    ctx.close(promise: nil)

                case .failure(let error):
                    // Covers the `OriginResolverError.selfReferential` trip, so
                    // a resolver answer that points back at this listener is
                    // visible to the event stream and not just the log.
                    let event = self.emitEvent(
                        "transparent_proxy.direct_failed",
                        detail: "host=\(host) started_cause=\(startedCause.rawValue) current_cause=\(self.directModeProvider().rawValue) dial_ms=\((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) error=\(error.displayDescription)"
                    )
                    // The origin lookup goes over DoH on every route we have
                    // (direct, via upstream, via our own listener). It runs
                    // exactly when the network just changed, and when the
                    // physical path is gone all routes fail together — the
                    // expected outcome of a fallback during an outage, not a
                    // fault in the relay: 140 such lines in three days of
                    // proxy.log, every one inside a "network lost" window.
                    var level: LogLevel = .error
                    if case .unresolved? = error as? OriginResolverError {
                        level = .warning
                    }
                    self.logger.log(
                        level,
                        "Transparent proxy: direct relay failed — \(event.detail ?? "")",
                        category: .proxy
                    )
                    ctx.close(promise: nil)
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

    func channelInactive(context: ChannelHandlerContext) {
        clientGone = true
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        clientGone = true
        logger.log(.warning, "Transparent proxy: client error — \(error.displayDescription)", category: .proxy)
        context.close(promise: nil)
    }

    /// `pooledTunnel` distinguishes a channel the `CONNECTCoordinator` registered
    /// in the connection pool from one we dialed ourselves on the direct path.
    /// Only the former has a dedicated-tunnel entry to retire on close.
    @discardableResult
    func attachRelay(
        context: ChannelHandlerContext,
        upstreamChannel: Channel,
        initialData: ByteBuffer,
        pooledTunnel: Bool,
        target: String, endpoint: String?
    ) -> EventLoopFuture<Void> {
        let clientChannel = context.channel
        let diagnostics = TunnelRelayDiagnostics(
            target: target, transport: "transparent", route: pooledTunnel ? "upstream" : "direct", upstream: endpoint,
            causeProvider: directModeProvider, reporter: tunnelFailureReporter
        )

        var onUpstreamClose: (@Sendable () -> Void)?
        if pooledTunnel {
            let pool = connectionPool
            onUpstreamClose = { pool.removeDedicatedTunnelByChannel(upstreamChannel) }
        }

        let upstreamRelay = makeTunnelRelay(peer: clientChannel, diagnostics: diagnostics, side: .remote, onClose: onUpstreamClose)
        let clientRelay = makeTunnelRelay(peer: upstreamChannel, diagnostics: diagnostics, side: .client)

        let attached = context.pipeline.removeHandler(self).flatMap {
            clientChannel.pipeline.addHandler(clientRelay)
        }.flatMapError { error in
            diagnostics.failed(error, on: .client, operation: .setup)
            return clientChannel.eventLoop.makeFailedFuture(error)
        }.flatMap {
            let remoteAttached: EventLoopFuture<Void>
            if upstreamChannel.isActive {
                remoteAttached = pooledTunnel
                    ? CONNECTCoordinator.attachRelay(upstreamRelay, toUpstreamTunnel: upstreamChannel)
                    : upstreamChannel.pipeline.addHandler(upstreamRelay)
            } else {
                remoteAttached = upstreamChannel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel)
            }
            return remoteAttached.flatMapError { error in
                diagnostics.failed(error, on: .remote, operation: .setup)
                return upstreamChannel.eventLoop.makeFailedFuture(error)
            }
        }.hop(to: clientChannel.eventLoop)
        attached.whenComplete { result in
            switch result {
            case .success:
                // Initial ClientHello bytes take the same observed-write path
                // as all later data, once both halves are installed.
                if initialData.readableBytes > 0 {
                    clientChannel.pipeline.fireChannelRead(initialData)
                }
            case .failure:
                if pooledTunnel { self.connectionPool.removeDedicatedTunnelByChannel(upstreamChannel) }
                clientChannel.close(promise: nil)
                upstreamChannel.close(promise: nil)
            }
        }
        return attached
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
