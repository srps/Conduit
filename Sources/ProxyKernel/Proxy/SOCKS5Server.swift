// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOPosix

final class SOCKS5Server: @unchecked Sendable {
    private let group: EventLoopGroup
    private let connectCoordinator: CONNECTCoordinator
    private let logger: any LogSink
    /// `(isDirect, cause)`. SOCKS5 doesn't log per-direct-failure today (it
    /// silently sends reply 0x05), so the `cause` is currently unused — but the
    /// signature stays consistent with HTTPProxyHandler so future telemetry
    /// (Phase 7) can surface SOCKS5-direct-failure counts by cause.
    private let directModeProvider: () -> (Bool, DirectModeCause)
    private let pacRoutingEngine: PACRoutingEngine?
    private let configProvider: () -> ProxyConfig
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let gatewayMode: Bool
    private let auditSink: (any ConnectionAuditSink)?
    private let onConnectionOpened: @Sendable (ActiveConnectionInfo) -> Void
    private let onConnectionClosed: @Sendable (UUID) -> Void
    private let onConnectionActivity: @Sendable (ConnectionActivity) -> Void
    private let inboundBudget: InboundConnectionBudget
    private let handshakeTimeout: TimeAmount
    private let nameRejectionGate: RuntimeEventRepeatGate
    private var serverChannel: Channel?

    var listeningHost: String? {
        serverChannel?.localAddress?.ipAddress
    }

    var listeningPort: Int? {
        serverChannel?.localAddress?.port
    }

    init(
        group: EventLoopGroup,
        connectCoordinator: CONNECTCoordinator,
        logger: any LogSink,
        directModeProvider: @escaping () -> (Bool, DirectModeCause),
        pacRoutingEngine: PACRoutingEngine?,
        configProvider: @escaping () -> ProxyConfig,
        gatewayMode: Bool,
        inboundBudget: InboundConnectionBudget = InboundConnectionBudget(),
        handshakeTimeout: TimeAmount = .seconds(10),
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        auditSink: (any ConnectionAuditSink)? = nil,
        onConnectionOpened: @Sendable @escaping (ActiveConnectionInfo) -> Void = { _ in },
        onConnectionClosed: @Sendable @escaping (UUID) -> Void = { _ in },
        onConnectionActivity: @Sendable @escaping (ConnectionActivity) -> Void = { _ in },
        nameRejectionGate: RuntimeEventRepeatGate = RuntimeEventRepeatGate()
    ) {
        precondition(handshakeTimeout.nanoseconds > 0)
        self.nameRejectionGate = nameRejectionGate
        self.inboundBudget = inboundBudget
        self.handshakeTimeout = handshakeTimeout
        self.group = group
        self.connectCoordinator = connectCoordinator
        self.logger = logger
        self.directModeProvider = directModeProvider
        self.pacRoutingEngine = pacRoutingEngine
        self.configProvider = configProvider
        self.gatewayMode = gatewayMode
        self.eventSink = eventSink
        self.auditSink = auditSink
        self.onConnectionOpened = onConnectionOpened
        self.onConnectionClosed = onConnectionClosed
        self.onConnectionActivity = onConnectionActivity
    }

    func start(host: String, port: Int) async throws {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpNoDelay, value: 1)
            .childChannelInitializer { channel in
                guard self.inboundBudget.admit(
                    channel, protocolName: "socks5", config: self.configProvider(),
                    logger: self.logger, eventSink: self.eventSink
                ) else {
                    return channel.close().flatMap { channel.eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
                }
                var future = channel.eventLoop.makeSucceededVoidFuture()
                if self.gatewayMode {
                    nonisolated(unsafe) let configProvider = self.configProvider
                    let filter = ClientIPFilter(
                        allowedIPsProvider: { Set(configProvider().allowedClients) },
                        logger: self.logger
                    )
                    future = future.flatMap { channel.pipeline.addHandler(filter) }
                }
                return future.flatMap {
                    channel.pipeline.addHandler(
                        SOCKS5Handler(
                            connectCoordinator: self.connectCoordinator,
                            logger: self.logger,
                            directModeProvider: self.directModeProvider,
                            pacRoutingEngine: self.pacRoutingEngine,
                            configProvider: self.configProvider,
                            gatewayMode: self.gatewayMode,
                            handshakeTimeout: self.handshakeTimeout,
                            eventSink: self.eventSink,
                            auditSink: self.auditSink,
                            onConnectionOpened: self.onConnectionOpened,
                            onConnectionClosed: self.onConnectionClosed,
                            onConnectionActivity: self.onConnectionActivity,
                            nameRejectionGate: self.nameRejectionGate
                        )
                    )
                }
            }
        serverChannel = try await bootstrap.bind(host: host, port: port).get()
        let actualHost = serverChannel?.localAddress?.ipAddress ?? host
        let actualPort = serverChannel?.localAddress?.port ?? port
        logger.log(.notice, "SOCKS5 proxy listening on \(actualHost):\(actualPort).", category: .proxy)
    }

    func stop() async {
        if let serverChannel {
            _ = try? await serverChannel.close().get()
        }
        serverChannel = nil
    }
}

final class SOCKS5Handler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let connectCoordinator: CONNECTCoordinator
    private let logger: any LogSink
    private let directModeProvider: () -> (Bool, DirectModeCause)
    private let pacRoutingEngine: PACRoutingEngine?
    private let configProvider: () -> ProxyConfig
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let gatewayMode: Bool
    private let auditSink: (any ConnectionAuditSink)?
    private let onConnectionOpened: @Sendable (ActiveConnectionInfo) -> Void
    private let onConnectionClosed: @Sendable (UUID) -> Void
    private let onConnectionActivity: @Sendable (ConnectionActivity) -> Void
    private enum State { case greeting, request, routing, relaying }
    private var state: State = .greeting
    private let handshakeTimeout: TimeAmount
    private let nameRejectionGate: RuntimeEventRepeatGate
    private var handshakeDeadline: Scheduled<Void>?
    private var exchange: ProxyExchange?
    private var accumulated = ByteBufferAllocator().buffer(capacity: 512)

    init(
        connectCoordinator: CONNECTCoordinator,
        logger: any LogSink,
        directModeProvider: @escaping () -> (Bool, DirectModeCause),
        pacRoutingEngine: PACRoutingEngine?,
        configProvider: @escaping () -> ProxyConfig,
        gatewayMode: Bool,
        handshakeTimeout: TimeAmount = .seconds(10),
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        auditSink: (any ConnectionAuditSink)? = nil,
        onConnectionOpened: @Sendable @escaping (ActiveConnectionInfo) -> Void,
        onConnectionClosed: @Sendable @escaping (UUID) -> Void,
        onConnectionActivity: @Sendable @escaping (ConnectionActivity) -> Void,
        nameRejectionGate: RuntimeEventRepeatGate
    ) {
        precondition(handshakeTimeout.nanoseconds > 0)
        self.handshakeTimeout = handshakeTimeout
        self.nameRejectionGate = nameRejectionGate
        self.connectCoordinator = connectCoordinator
        self.logger = logger
        self.directModeProvider = directModeProvider
        self.pacRoutingEngine = pacRoutingEngine
        self.configProvider = configProvider
        self.gatewayMode = gatewayMode
        self.eventSink = eventSink
        self.auditSink = auditSink
        self.onConnectionOpened = onConnectionOpened
        self.onConnectionClosed = onConnectionClosed
        self.onConnectionActivity = onConnectionActivity
    }

    func handlerAdded(context: ChannelHandlerContext) {
        nonisolated(unsafe) let context = context
        // Total greeting + request deadline: drip-fed bytes never reset it.
        handshakeDeadline = context.eventLoop.scheduleTask(in: handshakeTimeout) { [self] in
            guard state == .greeting || state == .request else { return }
            let event = RuntimeEvent(kind: .connection, event: "connection.socks5_handshake_timeout")
            eventSink?(event)
            logger.log(.warning, event.event, category: .proxy)
            context.close(promise: nil)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        cancelHandshakeDeadline()
    }

    private func cancelHandshakeDeadline() {
        handshakeDeadline?.cancel()
        handshakeDeadline = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        if state == .relaying {
            context.fireChannelRead(data)
            return
        }
        if state == .routing {
            logger.log(.warning, "SOCKS5: client sent data before routing completed; closing to avoid buffering unbounded early payload.", category: .proxy)
            context.close(promise: nil)
            return
        }

        // RFC 1928: greeting <= 257 bytes, CONNECT request <= 262 bytes.
        // A coalesced valid greeting still receives its method selection,
        // even when the later request/payload exceeds the negotiation bound.
        // Copy only the greeting's bounded prefix; never route the request.
        guard buf.readableBytes <= 519 - accumulated.readableBytes else {
            if state == .greeting {
                let prefixLength = min(buf.readableBytes, 257 - accumulated.readableBytes)
                if var prefix = buf.readSlice(length: prefixLength) {
                    accumulated.writeBuffer(&prefix)
                }
                _ = handleGreeting(context: context, buf: &accumulated)
            }
            let event = RuntimeEvent(kind: .connection, event: "connection.socks5_handshake_oversized")
            eventSink?(event)
            logger.log(.warning, event.event, category: .proxy)
            context.close(promise: nil)
            return
        }
        accumulated.writeBuffer(&buf)
        while true {
            switch state {
            case .greeting:
                guard handleGreeting(context: context, buf: &accumulated) else { return }
            case .request:
                guard handleRequest(context: context, buf: &accumulated) else { return }
            case .routing:
                return
            case .relaying:
                return
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        cancelHandshakeDeadline()
        exchange?.tunnelClosed()
        exchange = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        exchange?.finish(.failed(.client))
        logger.log(.warning, "SOCKS5 error: \(error.displayDescription)", category: .proxy)
        context.close(promise: nil)
    }

    @discardableResult
    private func handleGreeting(context: ChannelHandlerContext, buf: inout ByteBuffer) -> Bool {
        guard buf.readableBytes >= 2 else { return false }
        let base = buf.readerIndex
        guard let version: UInt8 = buf.getInteger(at: base),
              version == 5,
              let nmethods: UInt8 = buf.getInteger(at: base + 1) else {
            context.close(promise: nil)
            return false
        }
        let totalLength = 2 + Int(nmethods)
        guard buf.readableBytes >= totalLength else {
            return false
        }
        buf.moveReaderIndex(forwardBy: 2)
        let methods = buf.readBytes(length: Int(nmethods)) ?? []

        var response = context.channel.allocator.buffer(capacity: 2)
        response.writeInteger(UInt8(5))
        guard methods.contains(0x00) else {
            response.writeInteger(UInt8(0xFF))
            context.writeAndFlush(NIOAny(response), promise: nil)
            context.close(promise: nil)
            return false
        }
        response.writeInteger(UInt8(0x00))
        context.writeAndFlush(NIOAny(response), promise: nil)
        state = .request
        return true
    }

    @discardableResult
    private func handleRequest(context: ChannelHandlerContext, buf: inout ByteBuffer) -> Bool {
        guard buf.readableBytes >= 4 else { return false }
        let base = buf.readerIndex
        guard let version: UInt8 = buf.getInteger(at: base), version == 5,
              let cmd: UInt8 = buf.getInteger(at: base + 1), cmd == 1,
              let rsv: UInt8 = buf.getInteger(at: base + 2),
              let atyp: UInt8 = buf.getInteger(at: base + 3) else {
            sendReply(context: context, rep: 0x07)
            return false
        }
        guard rsv == 0 else {
            sendReply(context: context, rep: 0x01)
            return false
        }

        let totalLength: Int
        switch atyp {
        case 1:
            totalLength = 4 + 4 + 2
        case 3:
            guard buf.readableBytes >= 5, let len: UInt8 = buf.getInteger(at: base + 4) else { return false }
            totalLength = 4 + 1 + Int(len) + 2
        case 4:
            totalLength = 4 + 16 + 2
        default:
            sendReply(context: context, rep: 0x08)
            return false
        }
        guard buf.readableBytes >= totalLength else { return false }
        buf.moveReaderIndex(forwardBy: 4)

        let host: String
        switch atyp {
        case 1:
            let bytes = buf.readBytes(length: 4)!
            host = bytes.map { String($0) }.joined(separator: ".")
        case 3:
            let length = Int(buf.readInteger(as: UInt8.self)!)
            let name = buf.readString(length: length)!
            // Every log line, event and CONNECT below names this host as it is, so a name that is not one goes no further.
            guard HostSyntax.isHost(name) else {
                reportRejectedName(byteCount: length)
                sendReply(context: context, rep: 0x01)
                return false
            }
            host = name
        case 4:
            let bytes = buf.readBytes(length: 16)!
            let parts = stride(from: 0, to: 16, by: 2).map { i in
                String(format: "%x", UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]))
            }
            host = parts.joined(separator: ":")
        default:
            sendReply(context: context, rep: 0x08)
            return false
        }

        guard buf.readableBytes >= 2, let port: UInt16 = buf.readInteger() else {
            sendReply(context: context, rep: 0x01)
            return false
        }

        guard buf.readableBytes == 0 else {
            let event = RuntimeEvent(kind: .connection, event: "connection.socks5_early_payload_rejected")
            eventSink?(event)
            logger.log(.warning, event.event, category: .proxy)
            context.close(promise: nil)
            return false
        }
        cancelHandshakeDeadline()
        state = .routing

        if MetadataBlocklist.isBlocked(host: host, gatewayMode: gatewayMode) {
            logger.log(.warning, "SOCKS5: blocked connection to \(host):\(port) (metadata/loopback protection).", category: .proxy)
            sendReply(context: context, rep: 0x02)
            return false
        }

        let (isDirectMode, directCause) = directModeProvider()
        let directModeBypass = isDirectMode && directCause.routesClientTrafficDirectly
        let currentConfig = configProvider()
        let forceProxy = NoProxyMatcher.matchesAny(host: host, patterns: currentConfig.forceProxyHosts)
        if forceProxy && !directModeBypass {
            let event = RuntimeEvent(kind: .routing, event: "routing.socks5_force_proxy", detail: "\(host):\(port)")
            eventSink?(event)
            logger.log(.debug, "\(event.event): \(event.detail ?? "")", category: .proxy)
        }
        // Force rules skip PAC just as they do in HTTP/CONNECT. Intentional
        // direct states retain precedence; degraded states retain proxy policy.
        if HTTPProxyHandler.shouldEvaluatePAC(isDirectMode: directModeBypass, forceProxy: forceProxy),
           let pacRoutingEngine {
            let pacHost = host.contains(":") ? "[\(host)]" : host
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            nonisolated(unsafe) let ctx = context
            pacRoutingEngine.decisionFuture(for: "https://\(pacHost):\(port)/", host: host, on: ctx.eventLoop)
                .whenComplete { result in
                    guard ctx.channel.isActive else { return }
                    // The SOCKS listener has no direct fallback after an
                    // upstream failure; the flag only decides whether a
                    // promoted DIRECT may be used (#50).
                    let pacPlan = HTTPProxyHandler.pacPlan(
                        for: result, config: currentConfig,
                        directFallbackAllowed: HTTPProxyHandler.directFallbackAllowed(
                            strictMode: currentConfig.strictMode, cause: directCause
                        ),
                        host: host, engine: pacRoutingEngine
                    )
                    self.finishRequestRouting(
                        host: host,
                        port: port,
                        context: ctx,
                        currentConfig: currentConfig,
                        directModeBypass: directModeBypass,
                        directCause: directCause,
                        pacPlan: pacPlan
                    )
                }
            return false
        }

        finishRequestRouting(
            host: host,
            port: port,
            context: context,
            currentConfig: currentConfig,
            directModeBypass: directModeBypass,
            directCause: directCause,
            pacPlan: .noOpinion
        )
        return false
    }

    /// One shared key, and only the name's length, as for `connection.tunnel_target_rejected`: a local client chose
    /// every byte of the name and how often to send one, so no redaction of it can promise to hide what it put there.
    private func reportRejectedName(byteCount: Int) {
        guard let suppressed = nameRejectionGate.admit(host: "", reason: "connection.socks5_name_rejected") else { return }
        let event = RuntimeEvent(
            kind: .connection, event: "connection.socks5_name_rejected",
            detail: "name_bytes=\(byteCount) suppressed=\(suppressed)"
        )
        eventSink?(event)
        logger.log(.warning, "\(event.event) \(event.detail ?? ""): not a host name or address; refused before routing.", category: .proxy)
    }

    private func finishRequestRouting(
        host: String,
        port: UInt16,
        context: ChannelHandlerContext,
        currentConfig: ProxyConfig,
        directModeBypass: Bool,
        directCause: DirectModeCause,
        pacPlan: PACRoutePlan
    ) {
        // Reached from future callbacks (PAC routing, connect attempts) — the
        // handler's state machine is loop-confined by convention, so verify
        // it in debug builds (STYLE: assert invariants).
        context.eventLoop.assertInEventLoop()
        let pacBypass = pacPlan == .direct
        let pacProxyChain = pacPlan.proxyChain
        // Read pattern lists fresh per request so config-reload changes to
        // `noProxyHosts` / `forceProxyHosts` apply without restarting the SOCKS listener
        // (mirrors the HTTP proxy handler — see HTTPProxyHandler.channelRead).
        let bypassesPAC = NoProxyMatcher.shouldBypass(
            host: host,
            patterns: currentConfig.noProxyHosts + currentConfig.implicitBypassHosts,
            forceProxy: currentConfig.forceProxyHosts
        )
            || directModeBypass
        let bypass = bypassesPAC || pacBypass
        let session = ProxyExchange(scheme: .socks5, clientAddress: context.remoteAddress?.ipAddress,
                                    sink: auditSink, onClosed: onConnectionClosed)
        let info = ActiveConnectionInfo(
            id: session.id,
            destination: "\(host):\(port)",
            upstream: bypass ? "DIRECT" : "SOCKS5",
            method: "SOCKS5", startedAt: session.startedAt,
            tunnel: true
        )
        exchange = session
        session.open(info, pac: pacPlan, bypass: bypassesPAC)
        onConnectionOpened(info)

        if bypass {
            session.select("DIRECT")
            logger.log(.info, "SOCKS5 DIRECT to \(host):\(port)", category: .proxy)
            connectDirect(host: host, port: port, context: context)
        } else {
            logger.log(.info, "SOCKS5 CONNECT via upstream to \(host):\(port)", category: .proxy)
            connectViaUpstream(
                host: host,
                port: port,
                context: context,
                proxyChain: pacProxyChain,
                failureLogLevel: HTTPProxyHandler.upstreamFailureLogLevel(for: directCause)
            )
        }
    }

    private func connectDirect(host: String, port: UInt16, context: ChannelHandlerContext) {
        nonisolated(unsafe) let ctx = context
        let clientEL = ctx.eventLoop
        let logger = self.logger
        let gatewayMode = self.gatewayMode
        let sockets = connectCoordinator.socketRegistry

        // Same direct-dial policy as `HTTPProxyHandler`: link-local literals
        // get a short budget and a remembered timeout fails the next attempt at once.
        LinkLocalConnectPolicy.dial(host: host, port: Int(port), on: clientEL, eventSink: eventSink) { connectTimeout in
            let makeBootstrap: @Sendable () -> ClientBootstrap = {
                ClientBootstrap(group: clientEL)
                    .resolver(AddressFamilyAwareResolver(group: clientEL))
                    .connectTimeout(connectTimeout)
                    .channelOption(ChannelOptions.tcpNoDelay, value: 1)
            }

            return makeBootstrap()
                .connect(host: host, port: Int(port))
                .flatMap { upstreamChannel -> EventLoopFuture<Channel> in
                    // Mirror the HTTP handler's direct path: NIO's happy-eyeballs
                    // connector can hand back a half-open channel (remoteAddress nil)
                    // that later fails; fall back to an explicit first-A-record IPv4
                    // connect. Shared, unit-tested logic — see HalfOpenChannelFallback.
                    if upstreamChannel.remoteAddress == nil {
                        logger.log(.warning, "SOCKS5: half-open channel detected for \(host):\(port) (remoteAddress nil); falling back to explicit IPv4 connect", category: .proxy)
                    }
                    return HalfOpenChannelFallback.apply(
                        upstreamChannel: upstreamChannel,
                        host: host,
                        port: Int(port),
                        on: clientEL,
                        ipv4Reconnect: { address in
                            logger.log(.info, "SOCKS5: half-open fallback reconnecting to \(host):\(port) via IPv4 \(address)", category: .proxy)
                            return makeBootstrap().connect(to: address)
                        }
                    )
                }
        }
            .flatMapThrowing { channel -> Channel in
                // DNS-rebinding guard: re-check the *resolved* peer against the
                // metadata/loopback blocklist (the pre-connect host check can't
                // see a hostname that resolves to a blocked literal).
                if gatewayMode,
                   let ip = channel.remoteAddress?.ipAddress,
                   MetadataBlocklist.isBlockedResolvedAddress(ip, gatewayMode: gatewayMode) {
                    logger.log(.warning, "SOCKS5: blocked direct connection to \(host):\(port): resolved to \(ip) (metadata/loopback protection).", category: .proxy)
                    channel.close(promise: nil)
                    throw MetadataBlocklist.BlockedAddressError(host: host, resolvedIP: ip)
                }
                try sockets.register(channel, route: .direct, target: "\(host):\(port)")
                return channel
            }
            .whenComplete { result in
                switch result {
                case .success(let upstream):
                    self.attachRelay(context: ctx, upstream: upstream)
                case .failure(let error):
                    // A blocked rebinding peer is a policy denial (0x02, not
                    // allowed by ruleset); every other connect failure is a
                    // general SOCKS5 failure (0x05).
                    let rep: UInt8 = error is MetadataBlocklist.BlockedAddressError ? 0x02 : 0x05
                    self.exchange?.finish(.failed(HTTPProxyHandler.directPathFailureClass(error)))
                    self.sendReply(context: ctx, rep: rep)
                }
            }
    }

    private func connectViaUpstream(
        host: String,
        port: UInt16,
        context: ChannelHandlerContext,
        proxyChain: [UpstreamProxy],
        failureLogLevel: LogLevel
    ) {
        nonisolated(unsafe) let ctx = context
        let clientEL = ctx.eventLoop
        let target = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let authSource = context.remoteAddress?.ipAddress
        connectCoordinator.connectUpstreamTunnel(target: target, authSource: authSource, proxyChain: proxyChain, for: ctx.channel, exchange: exchange)
            .hop(to: clientEL)
            .whenComplete { result in
                switch result {
                case .success(let (upstream, endpoint, authMethod)):
                    self.logger.log(.notice, "SOCKS5 tunnel via \(endpoint) for \(host):\(port)", category: .proxy)
                    if let id = self.exchange?.id, let authMethod {
                        self.onConnectionActivity(ConnectionActivity(connectionID: id, authMethod: authMethod))
                    }
                    self.attachRelay(context: ctx, upstream: upstream, upstreamEndpoint: endpoint, authMethod: authMethod)
                case .failure(let error):
                    guard ctx.channel.isActive else {
                        // `channelInactive` settled the exchange as the client's.
                        return self.logger.log(.info, "SOCKS5 tunnel abandoned by the client before setup completed: \(error.displayDescription)", category: .proxy)
                    }
                    self.logger.log(failureLogLevel, "SOCKS5 upstream tunnel failed: \(error.displayDescription)", category: .proxy)
                    self.exchange?.finish(.failed(HTTPProxyHandler.upstreamPathFailureClass(error)))
                    self.sendReply(context: ctx, rep: 0x05)
                }
            }
    }

    private func attachRelay(
        context: ChannelHandlerContext, upstream: Channel, upstreamEndpoint: String? = nil, authMethod: String? = nil
    ) {
        context.eventLoop.assertInEventLoop()
        upstream.assertDialed(on: context.eventLoop)
        guard let exchange, context.channel.isActive else {
            upstream.close(promise: nil)
            return
        }
        sendReply(context: context, rep: 0x00)
        state = .relaying
        let clientChannel = context.channel
        let remote: RequestFailureClass = upstreamEndpoint == nil ? .origin : .upstream
        let clientRelay = SOCKSTunnelRelay(
            peer: upstream, exchange: exchange, onActivity: onConnectionActivity, direction: .sent, remote: remote
        )
        let upstreamRelay = SOCKSTunnelRelay(
            peer: clientChannel, exchange: exchange, onActivity: onConnectionActivity, direction: .received, remote: remote
        )
        context.pipeline.addHandler(clientRelay).flatMap {
            upstreamEndpoint != nil
                ? CONNECTCoordinator.attachRelay(upstreamRelay, toUpstreamTunnel: upstream)
                : upstream.pipeline.addHandler(upstreamRelay)
        }.whenComplete { result in
            switch result {
            case .success:
                exchange.established(upstreamEndpoint ?? "DIRECT", authMethod: authMethod)
                clientChannel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
            case .failure(let error):
                exchange.finish(.failed(.local))
                self.logger.log(.error, "SOCKS5 tunnel setup failed: \(error.displayDescription)", category: .proxy)
                clientChannel.close(mode: .all, promise: nil)
                upstream.close(mode: .all, promise: nil)
            }
        }
    }

    private func sendReply(context: ChannelHandlerContext, rep: UInt8) {
        var buf = context.channel.allocator.buffer(capacity: 10)
        buf.writeInteger(UInt8(5))
        buf.writeInteger(rep)
        buf.writeInteger(UInt8(0))
        buf.writeInteger(UInt8(1))
        buf.writeRepeatingByte(0, count: 4)
        buf.writeInteger(UInt16(0))
        context.writeAndFlush(NIOAny(buf), promise: nil)
        if rep != 0x00 {
            context.close(promise: nil)
        }
    }
}

private final class SOCKSTunnelRelay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    enum Direction { case sent, received }

    let peer: Channel
    private let exchange: ProxyExchange
    private let onActivity: @Sendable (ConnectionActivity) -> Void
    private let direction: Direction
    private let remote: RequestFailureClass

    init(
        peer: Channel,
        exchange: ProxyExchange,
        onActivity: @Sendable @escaping (ConnectionActivity) -> Void,
        direction: Direction, remote: RequestFailureClass
    ) {
        self.peer = peer
        self.exchange = exchange
        self.onActivity = onActivity
        self.direction = direction
        self.remote = remote
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        let byteCount = buf.readableBytes

        if byteCount > 0 {
            let id = exchange.id
            let activity: ConnectionActivity
            switch direction {
            case .sent:
                activity = ConnectionActivity(connectionID: id, bytesSent: byteCount)
            case .received:
                activity = ConnectionActivity(connectionID: id, bytesReceived: byteCount)
            }
            onActivity(activity)
        }

        if exchange.auditing {
            exchange.observeRelayWrite(peer.writeAndFlush(buf), count: byteCount, fromClient: direction == .sent, remote: remote)
        } else {
            peer.writeAndFlush(buf, promise: nil)
        }
        if !peer.isWritable {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            peer.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer.close(mode: .all, promise: nil)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        exchange.finish(.failed(direction == .sent ? .client : remote))
        peer.close(mode: .all, promise: nil)
        context.close(promise: nil)
    }
}
