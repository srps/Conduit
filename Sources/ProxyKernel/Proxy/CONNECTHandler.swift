// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

package enum ProxyPipelineNames {
    package static let serverDecoder = "serverDecoder"
    package static let serverEncoder = "serverEncoder"
    package static let serverExpectContinue = "serverExpectContinue"
    package static let serverHandler = "serverHandler"
    package static let upstreamDecoder = "upstreamDecoder"
    package static let upstreamEncoder = "upstreamEncoder"
}

package final class CONNECTCoordinator: @unchecked Sendable {
    private let pool: ConnectionPool
    private let authenticatorProvider: (UpstreamProxy) throws -> ProxyAuthenticator
    private let logger: any LogSink
    private let authHandshakeLimiter: AuthHandshakeLimiter
    private let authLimitProvider: @Sendable () -> AuthHandshakeLimiter.Limits
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let tunnelFailureReporter: TunnelFailureReporter
    private let directModeProvider: @Sendable () -> DirectModeCause
    private let targetRejectionGate: RuntimeEventRepeatGate

    package init(
        pool: ConnectionPool,
        authenticatorProvider: @escaping (UpstreamProxy) throws -> ProxyAuthenticator,
        logger: any LogSink,
        authHandshakeLimiter: AuthHandshakeLimiter = AuthHandshakeLimiter(),
        authLimitProvider: @escaping @Sendable () -> AuthHandshakeLimiter.Limits = {
            AuthHandshakeLimiter.Limits(total: 512, perSource: 128)
        },
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        directModeProvider: @escaping @Sendable () -> DirectModeCause = { .none },
        targetRejectionGate: RuntimeEventRepeatGate = RuntimeEventRepeatGate()
    ) {
        self.targetRejectionGate = targetRejectionGate
        self.pool = pool
        self.authenticatorProvider = authenticatorProvider
        self.logger = logger
        self.authHandshakeLimiter = authHandshakeLimiter
        self.authLimitProvider = authLimitProvider
        self.eventSink = eventSink
        self.directModeProvider = directModeProvider
        self.tunnelFailureReporter = TunnelFailureReporter(logger: logger, eventSink: eventSink)
    }

    /// The runtime's outbound socket registry, for a caller dialing DIRECT
    /// beside this coordinator (#156).
    package var socketRegistry: OutboundSocketRegistry { pool.socketRegistry }

    /// Establish CONNECT tunnel to upstream proxy, returning the raw tunnel channel.
    /// Uses the configured ProxyAuthenticator for 407 challenge-response.
    /// Retries with the next upstream on connection failure.
    /// `clientLoop` is the loop of the client channel the tunnel will be relayed to; every attempt dials on it, so
    /// the relay's two channels share one loop. `nil` when no client channel exists.
    package func connectUpstreamTunnel(
        target: String,
        authSource: String? = nil,
        proxyChain: [UpstreamProxy] = [],
        on clientLoop: EventLoop? = nil
    ) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> {
        // Every path that tunnels through an upstream comes through here, and `target` is written into an authenticated request.
        guard TunnelAuthority.isWritable(target) else {
            reportRejectedTarget(target)
            return pool.eventLoop.makeFailedFuture(ConnectionPoolError.malformedTunnelTarget)
        }
        if !proxyChain.isEmpty {
            return attemptTunnel(target: target, authSource: authSource, proxyChain: proxyChain, index: 0, on: clientLoop)
        }
        let maxRetries = pool.enabledUpstreamCount
        return attemptTunnel(target: target, authSource: authSource, attempt: 1, maxRetries: maxRetries, on: clientLoop)
    }

    /// One shared key: the target is whatever a local client sent, so a key per target would let a client that names a
    /// new one each time report on every request. For the same reason the report shows only the target's length: no
    /// redaction of text a client chose can promise to hide the credentials or the line breaks it put there.
    private func reportRejectedTarget(_ target: String) {
        guard let suppressed = targetRejectionGate.admit(host: "", reason: "connection.tunnel_target_rejected") else { return }
        let event = RuntimeEvent(
            kind: .connection, event: "connection.tunnel_target_rejected",
            detail: "target_bytes=\(target.utf8.count) suppressed=\(suppressed)"
        )
        eventSink?(event)
        logger.log(.warning, "\(event.event) \(event.detail ?? ""): not one visible-ASCII token; no upstream was dialled.", category: .proxy)
    }

    private func attemptTunnel(
        target: String,
        authSource: String?,
        proxyChain: [UpstreamProxy],
        index: Int,
        on clientLoop: EventLoop?
    ) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> {
        let forcedProxy = proxyChain[index]
        return attemptTunnel(
            target: target,
            authSource: authSource,
            forcedProxy: forcedProxy,
            on: clientLoop
        ).flatMapError { [weak self] error in
            // Local refusals end here: another upstream would not help, and
            // after a VPN-transition sweep routing may have left the upstreams.
            // A 407 under None goes to the client; another upstream or DIRECT would hide that the proxy wants a sign-in.
            if ConnectionPoolError.isAuthHandshakeLimitExceeded(error) || ConnectionPoolError.isVPNTransitionDuringConnect(error)
                || ConnectionPoolError.isConnectionTrackingFull(error) || ConnectionPoolError.isUpstreamSignInRequest(error) {
                let el = self?.pool.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
                return el.makeFailedFuture(error)
            }
            guard let self, index + 1 < proxyChain.count else {
                let el = self?.pool.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
                return el.makeFailedFuture(error)
            }
            let next = proxyChain[index + 1].endpoint
            self.logger.log(.warning, "PAC upstream \(forcedProxy.endpoint) failed for \(SensitiveValueSanitizer.observableTarget(target)), trying \(next).", category: .proxy)
            return self.attemptTunnel(target: target, authSource: authSource, proxyChain: proxyChain, index: index + 1, on: clientLoop)
        }
    }

    private func attemptTunnel(
        target: String,
        authSource: String?,
        attempt: Int,
        maxRetries: Int,
        on clientLoop: EventLoop?
    ) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> {
        return attemptTunnel(target: target, authSource: authSource, forcedProxy: nil, on: clientLoop).flatMapError { [weak self] error -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> in
            // Local refusals end here: another upstream would not help, and
            // after a VPN-transition sweep routing may have left the upstreams.
            // A 407 under None goes to the client; another upstream or DIRECT would hide that the proxy wants a sign-in.
            if ConnectionPoolError.isAuthHandshakeLimitExceeded(error) || ConnectionPoolError.isVPNTransitionDuringConnect(error)
                || ConnectionPoolError.isConnectionTrackingFull(error) || ConnectionPoolError.isUpstreamSignInRequest(error) {
                let el = self?.pool.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
                return el.makeFailedFuture(error)
            }
            guard let self, attempt < maxRetries else {
                let el = self?.pool.eventLoop ?? MultiThreadedEventLoopGroup.singleton.next()
                return el.makeFailedFuture(error)
            }
            let next = self.pool.switchToNextUpstream() ?? "unknown"
            self.logger.log(.warning, "Upstream failed for \(SensitiveValueSanitizer.observableTarget(target)), switching to \(next) (attempt \(attempt + 1)/\(maxRetries)).", category: .proxy)
            return self.attemptTunnel(target: target, authSource: authSource, attempt: attempt + 1, maxRetries: maxRetries, on: clientLoop)
        }
    }

    private func attemptTunnel(
        target: String,
        authSource: String?,
        forcedProxy: UpstreamProxy?,
        on clientLoop: EventLoop?
    ) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> {
        let pool = self.pool
        return pool.makeDedicatedTunnelConnection(forcedProxy: forcedProxy, target: target, on: clientLoop) { [weak self] (connection: PooledUpstreamConnection) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> in
            guard let self else {
                pool.abandonDedicatedTunnel(connection, target: target)
                return connection.channel.eventLoop.makeFailedFuture(ConnectionPoolError.tunnelCoordinatorReleased)
            }

            self.logger.log(.info, "CONNECT handshake to \(connection.proxy.endpoint) for \(SensitiveValueSanitizer.observableTarget(target))", category: .proxy)

            let promise = connection.channel.eventLoop.makePromise(of: PooledUpstreamConnection.self)
            let handler = RawConnectHandshakeHandler(
                connection: connection,
                authenticatorProvider: self.authenticatorProvider,
                target: target,
                authSource: authSource,
                authHandshakeLimiter: self.authHandshakeLimiter,
                authLimitProvider: self.authLimitProvider,
                eventSink: self.eventSink,
                responseTimeout: pool.upstreamResponseTimeout,
                promise: promise,
                logger: self.logger
            )

            return connection.channel.pipeline.addHandler(handler, name: Self.handshakeHandlerName).flatMap {
                handler.start()
                return promise.futureResult
            }.flatMap { (established: PooledUpstreamConnection) -> EventLoopFuture<(channel: Channel, endpoint: String, authMethod: String?)> in
                // The handshake handler stays, holding reads paused and any
                // server-first bytes, until `attachRelay` hands them over.
                return established.channel.eventLoop.makeSucceededFuture(
                    (channel: established.channel, endpoint: established.proxy.endpoint, authMethod: established.authMethod)
                )
            }.flatMapError { error in
                connection.channel.close(mode: .all, promise: nil)
                pool.removeDedicatedTunnel(connection)
                // A VPN-transition sweep closed it mid-handshake (#148): the
                // upstream did nothing wrong, and it is not retried.
                let error: Error = connection.wasRetiredByVPNTransition ? ConnectionPoolError.vpnTransitionDuringConnect : error
                return connection.channel.eventLoop.makeFailedFuture(error)
            }
        }
    }

    private static let handshakeHandlerName = "rawConnectHandshake"

    /// Install the relay that consumes a tunnel from `connectUpstreamTunnel`.
    /// Every consumer attaches through here: the handshake handler holds the
    /// tunnel's reads paused and any bytes the server sent first (in the
    /// 2xx's read or after it), and releases them into `relay`, in order and
    /// once, only when its removal follows the relay's installation.
    package static func attachRelay(
        _ relay: any ChannelHandler & Sendable,
        toUpstreamTunnel upstream: Channel
    ) -> EventLoopFuture<Void> {
        upstream.pipeline.addHandler(relay).flatMap {
            upstream.pipeline.removeHandler(name: handshakeHandlerName)
        }
    }

    package func establishTunnel(
        requestHead: HTTPRequestHead,
        clientContext: ChannelHandlerContext,
        proxyChain: [UpstreamProxy] = [],
        onTunnelClosed: @Sendable @escaping () -> Void
    ) -> EventLoopFuture<(endpoint: String, authMethod: String?)> {
        nonisolated(unsafe) let ctx = clientContext
        let clientEL = ctx.eventLoop
        let pool = self.pool
        let authSource = clientContext.remoteAddress?.ipAddress
        return connectUpstreamTunnel(target: requestHead.uri, authSource: authSource, proxyChain: proxyChain, on: clientEL)
            .hop(to: clientEL)
            .flatMap { [weak self] (upstreamChannel, endpoint, authMethod) in
                upstreamChannel.assertDialed(on: clientEL)
                let attached = self?.attachHTTPTunnel(
                    clientContext: ctx,
                    upstreamChannel: upstreamChannel,
                    target: requestHead.uri,
                    endpoint: endpoint,
                    onTunnelClosed: { pool.removeDedicatedTunnelByChannel(upstreamChannel); onTunnelClosed() }
                ) ?? clientEL.makeFailedFuture(ConnectionPoolError.invalidResponse)
                // The handshake handler holds the upstream's reads paused, so
                // a tunnel no relay took would never see its peer close.
                return attached.flatMapError { error in
                    pool.removeDedicatedTunnelByChannel(upstreamChannel)
                    upstreamChannel.close(mode: .all, promise: nil)
                    return clientEL.makeFailedFuture(error)
                }.map { (endpoint: endpoint, authMethod: authMethod) }
            }
    }

    private func attachHTTPTunnel(
        clientContext: ChannelHandlerContext,
        upstreamChannel: Channel,
        target: String,
        endpoint: String,
        onTunnelClosed: @Sendable @escaping () -> Void
    ) -> EventLoopFuture<Void> {
        let clientChannel = clientContext.channel
        let diagnostics = TunnelRelayDiagnostics(
            target: target, transport: "connect", route: "upstream", upstream: endpoint,
            causeProvider: directModeProvider, reporter: tunnelFailureReporter
        )

        var responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        responseHead.headers.add(name: "Content-Length", value: "0")
        responseHead.headers.add(name: "Connection", value: "keep-alive")

        clientContext.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
        return clientContext.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).flatMap {
            // Typed handlers must leave before the decoder so its leftover
            // raw bytes can never reach a typed unwrap.
            clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverExpectContinue)
        }.flatMap {
            clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverHandler)
        }.flatMap {
            clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverEncoder)
        }.flatMap {
            let clientRelay = makeTunnelRelay(
                peer: upstreamChannel, diagnostics: diagnostics, side: .client, onClose: onTunnelClosed
            )
            let upstreamRelay = makeTunnelRelay(peer: clientChannel, diagnostics: diagnostics, side: .remote)
            return clientChannel.pipeline.addHandler(clientRelay).flatMap {
                Self.attachRelay(upstreamRelay, toUpstreamTunnel: upstreamChannel)
            }
        }.flatMap {
            // Removal synchronously releases CONNECT's buffered raw bytes.
            // Both relays must be ready and every typed handler gone first.
            clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverDecoder)
        }
    }

}

/// Raw-byte CONNECT handshake that bypasses NIO's HTTP parser entirely.
/// Writes/reads raw HTTP text on the TCP connection so the parser state corruption
/// between the 407 challenge response and the follow-up request cannot occur.
/// Uses the ProxyAuthenticator protocol for scheme-agnostic auth (NTLM, Negotiate, etc.).
private final class RawConnectHandshakeHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let connection: PooledUpstreamConnection
    private let authenticatorProvider: (UpstreamProxy) throws -> ProxyAuthenticator
    private let target: String
    private let authSource: String?
    private let authHandshakeLimiter: AuthHandshakeLimiter
    private let authLimitProvider: @Sendable () -> AuthHandshakeLimiter.Limits
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let responseTimeout: TimeAmount
    private let promise: EventLoopPromise<PooledUpstreamConnection>
    private let logger: any LogSink

    private enum Phase { case awaitingChallenge, awaitingFinal }
    private var phase: Phase = .awaitingChallenge
    private var accumulated = ByteBufferAllocator().buffer(capacity: 4096)
    private var ctx: ChannelHandlerContext?
    private var authenticator: ProxyAuthenticator?
    private var lastAuthMethod: String?
    private var authPermit: AuthHandshakePermit?
    private var responseTimeoutTask: Scheduled<Void>?
    private var completed = false
    /// Set once a 2xx establishes the tunnel: reads are paused and anything
    /// that still arrives is tunnel data for the relay, not a response.
    private var awaitingRelay = false
    /// Reads are paused and later bytes held while the proxy's identity proof is checked.
    private var verifyingProxy = false

    init(
        connection: PooledUpstreamConnection,
        authenticatorProvider: @escaping (UpstreamProxy) throws -> ProxyAuthenticator,
        target: String,
        authSource: String?,
        authHandshakeLimiter: AuthHandshakeLimiter,
        authLimitProvider: @escaping @Sendable () -> AuthHandshakeLimiter.Limits,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        responseTimeout: TimeAmount,
        promise: EventLoopPromise<PooledUpstreamConnection>,
        logger: any LogSink
    ) {
        self.connection = connection
        self.authenticatorProvider = authenticatorProvider
        self.target = target
        self.authSource = authSource
        self.authHandshakeLimiter = authHandshakeLimiter
        self.authLimitProvider = authLimitProvider
        self.eventSink = eventSink
        self.responseTimeout = responseTimeout
        self.promise = promise
        self.logger = logger
    }

    func handlerAdded(context: ChannelHandlerContext) { self.ctx = context }
    func handlerRemoved(context: ChannelHandlerContext) {
        responseTimeoutTask?.cancel()
        responseTimeoutTask = nil
        self.ctx = nil
        // Removed before the answer: the socket closed (a VPN-transition
        // sweep, the upstream, a reset) and the pipeline tore down. Fail now;
        // the timeout that would have was just cancelled. The coordinator
        // attributes a sweep's close to the sweep (#156).
        fail(ChannelError.ioOnClosedChannel, context: nil, close: false)
        guard awaitingRelay else { return }
        awaitingRelay = false
        // Server-first bytes go to the relay installed after this handler.
        if accumulated.readableBytes > 0 {
            let serverFirst = accumulated
            accumulated = context.channel.allocator.buffer(capacity: 0)
            context.fireChannelRead(NIOAny(serverFirst))
            context.fireChannelReadComplete()
        }
        context.channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
    }

    func start() {
        guard let ctx else {
            promise.fail(ConnectionPoolError.invalidResponse)
            return
        }
        nonisolated(unsafe) let provider = self.authenticatorProvider
        let upstream = self.connection.proxy
        let host = upstream.host
        let eventLoop = ctx.eventLoop
        let handler = self
        nonisolated(unsafe) let capturedCtx = ctx
        guard beginAuthHandshake(host: connection.proxy.endpoint) else {
            fail(ConnectionPoolError.authHandshakeLimitExceeded, context: ctx, close: false)
            return
        }
        Task { @Sendable in
            do {
                let auth = try provider(upstream)
                if auth is NoSignInAuthenticator {
                    eventLoop.execute {
                        // No handshake follows, so the permit goes back before the CONNECT is sent.
                        handler.finishAuthHandshake()
                        handler.authenticator = auth
                        handler.lastAuthMethod = NoSignInAuthenticator.method
                        handler.writeRawConnect(authHeader: nil, context: capturedCtx)
                    }
                    return
                }
                let token = try await AuthCredentialRetry.shared.initialToken(
                    from: auth, host: host, outageKey: upstream.endpoint,
                    logger: handler.logger, eventSink: handler.eventSink
                )
                eventLoop.execute {
                    handler.authenticator = auth
                    handler.logger.log(.debug, "CONNECT + \(auth.scheme) initial for \(SensitiveValueSanitizer.observableTarget(handler.target))", category: .auth)
                    handler.recordAuthMethod(fromHeader: token)
                    handler.writeRawConnect(authHeader: token, context: capturedCtx)
                }
            } catch {
                eventLoop.execute {
                    handler.fail(error, context: capturedCtx, close: false)
                }
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        accumulated.writeBuffer(&buf)
        // Bounded by the read cycle in progress when the 2xx paused reads.
        guard !awaitingRelay, !verifyingProxy else { return }

        do {
            guard let response = try RawConnectResponseParser.parse(&accumulated) else { return }
            handleResponse(response, context: context)
        } catch {
            let event = RuntimeEvent(kind: .connection, event: "connection.upstream_invalid_response",
                                     detail: "upstream=\(connection.proxy.endpoint) malformed CONNECT response")
            eventSink?(event)
            logger.log(.warning, event.detail ?? event.event, category: .proxy)
            fail(error, context: context)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error, context: context)
    }

    private func handleResponse(_ response: RawHTTPResponse, context: ChannelHandlerContext) {
        logger.log(.debug, "Upstream raw response: \(response.statusCode) for \(SensitiveValueSanitizer.observableTarget(target))", category: .proxy)

        if response.isTunnelEstablished {
            verifyProxyThenSucceed(response, context: context)
            return
        }

        guard response.statusCode == 407 else {
            logger.log(.error, "Unexpected status \(response.statusCode) for \(SensitiveValueSanitizer.observableTarget(target))", category: .proxy)
            fail(ConnectionPoolError.upstreamReturnedStatus(response.statusCode, target: SensitiveValueSanitizer.observableTarget(target)), context: context)
            return
        }
        cancelResponseTimeout()
        if let none = authenticator as? NoSignInAuthenticator {
            none.signInRequested(host: connection.proxy.endpoint)
            fail(ConnectionPoolError.upstreamReturnedStatus(407, target: SensitiveValueSanitizer.observableTarget(target)), context: context)
            return
        }

        switch phase {
        case .awaitingChallenge:
            let authHeaders = response.headers(named: "Proxy-Authenticate")
            logger.log(.debug, "407 Proxy-Authenticate schemes: \(Self.redactedAuthChallengeSummary(authHeaders))", category: .auth)
            guard let auth = self.authenticator else {
                fail(ConnectionPoolError.authenticationRejected, context: context)
                return
            }
            let host = connection.proxy.host
            let eventLoop = context.eventLoop
            let handler = self
            nonisolated(unsafe) let ctx = context
            Task { @Sendable in
                do {
                    // nil here means the authenticator has no token to send. Since we're
                    // inside a 407 response, the proxy still demands auth — this is a rejection.
                    // (Successful mutual-auth completion arrives as 200, not 407; see RFC 4559 §4.)
                    guard let responseToken = try auth.processChallenge(headerValues: authHeaders, host: host) else {
                        eventLoop.execute {
                            handler.logger.log(.error, "No suitable challenge response for \(SensitiveValueSanitizer.observableTarget(handler.target))", category: .auth)
                            handler.fail(ConnectionPoolError.authenticationRejected, context: ctx)
                        }
                        return
                    }
                    eventLoop.execute {
                        handler.phase = .awaitingFinal
                        handler.accumulated.clear()
                        handler.logger.log(.debug, "CONNECT + \(auth.scheme) challenge-response for \(SensitiveValueSanitizer.observableTarget(handler.target))", category: .auth)
                        handler.recordAuthMethod(fromHeader: responseToken)
                        handler.writeRawConnect(authHeader: responseToken, context: ctx)
                    }
                } catch {
                    eventLoop.execute {
                        handler.fail(error, context: ctx)
                    }
                }
            }

        case .awaitingFinal:
            authenticator?.credentialsRejected(host: connection.proxy.host)
            logger.log(.error, "Auth rejected after challenge-response for \(SensitiveValueSanitizer.observableTarget(target))", category: .auth)
            fail(ConnectionPoolError.authenticationRejected, context: context)
        }
    }

    /// The tunnel opens only after the proxy's proof checks out. The response timeout keeps running meanwhile.
    private func verifyProxyThenSucceed(_ response: RawHTTPResponse, context: ChannelHandlerContext) {
        let headers = response.headers(named: "Proxy-Authenticate")
        let host = connection.proxy.host
        guard let auth = authenticator, carriesNegotiateToken(headers) else {
            // Without a token there is nothing to compute, so this stays on the loop.
            do {
                _ = try authenticator?.verifyProxyIdentity(headerValues: headers, host: host)
                tunnelEstablished()
            } catch {
                fail(error, context: context)
            }
            return
        }
        verifyingProxy = true
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        let eventLoop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: eventLoop)
        let ctx = context.loopBound
        Task { @Sendable in
            let outcome = Result { try auth.verifyProxyIdentity(headerValues: headers, host: host) }
            eventLoop.execute {
                handler.value.verifyingProxy = false
                switch outcome {
                case .success: handler.value.tunnelEstablished()
                case .failure(let error): handler.value.fail(error, context: ctx.value)
                }
            }
        }
    }

    private func tunnelEstablished() {
        logger.log(.debug, "CONNECT tunnel established for \(SensitiveValueSanitizer.observableTarget(target))", category: .proxy)
        succeed(connection)
    }

    private func writeRawConnect(authHeader: String?, context: ChannelHandlerContext) {
        // An auth callback that lands after the handshake ended (failed,
        // closed by a sweep) must not write or arm a timer.
        guard !completed, context.channel.isActive else { return }
        var request = "CONNECT \(target) HTTP/1.1\r\n"
        request += "Host: \(target)\r\n"
        if let authHeader { request += "Proxy-Authorization: \(authHeader)\r\n" }
        request += "Proxy-Connection: Keep-Alive\r\n"
        request += "\r\n"

        var buf = context.channel.allocator.buffer(capacity: request.utf8.count)
        buf.writeString(request)
        nonisolated(unsafe) let ctx = context
        resetResponseTimeout(context: ctx)
        ctx.writeAndFlush(NIOAny(buf)).whenFailure { error in
            self.fail(error, context: ctx)
        }
    }

    private func resetResponseTimeout(context: ChannelHandlerContext) {
        cancelResponseTimeout()
        nonisolated(unsafe) let ctx = context
        responseTimeoutTask = ctx.eventLoop.scheduleTask(in: responseTimeout) { [weak self] in
            guard let self else { return }
            self.eventSink?(ConnectionPool.upstreamResponseTimedOutEvent(
                uri: self.target,
                upstream: self.connection.proxy.endpoint
            ))
            self.fail(ConnectionPoolError.upstreamResponseTimedOut, context: ctx)
        }
    }

    private func cancelResponseTimeout() {
        responseTimeoutTask?.cancel()
        responseTimeoutTask = nil
    }

    private func succeed(_ connection: PooledUpstreamConnection) {
        guard !completed else { return }
        completed = true
        awaitingRelay = true
        // Pause before the promise's callbacks run, so no read can outrun
        // the relay; `handlerRemoved` resumes after handing the bytes over.
        // On the channel's own loop this applies immediately; it fails only
        // on a closed channel, whose bytes have nowhere to go anyway.
        ctx?.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        cancelResponseTimeout()
        finishAuthHandshake()
        connection.markAuthenticated(authMethod: lastAuthMethod ?? connection.authMethod)
        promise.succeed(connection)
    }

    private func fail(_ error: Error, context: ChannelHandlerContext?, close: Bool = true) {
        guard !completed else { return }
        completed = true
        cancelResponseTimeout()
        finishAuthHandshake()
        promise.fail(error)
        if close {
            context?.close(promise: nil)
        }
    }

    private func beginAuthHandshake(host: String) -> Bool {
        switch authHandshakeLimiter.acquire(source: authSource, limits: authLimitProvider()) {
        case .success(let permit):
            authPermit = permit
            return true
        case .failure(let rejection):
            emitAuthLimitEvent(rejection: rejection, host: host)
            return false
        }
    }

    private func finishAuthHandshake() {
        authPermit?.release()
        authPermit = nil
    }

    private func emitAuthLimitEvent(rejection: AuthHandshakeLimiter.Rejection, host: String) {
        let detail: String
        switch rejection {
        case .totalLimit(let total, let limit):
            detail = "host=\(host) scope=total pending=\(total) limit=\(limit)"
        case .perSourceLimit(let source, let total, let limit):
            detail = "host=\(host) scope=source source=\(source) pending=\(total) limit=\(limit)"
        }
        eventSink?(RuntimeEvent(kind: .auth, event: "auth.handshake_rejected", detail: detail))
    }

    private func recordAuthMethod(fromHeader header: String) {
        if let scheme = Self.authMethod(fromAuthorizationHeader: header) {
            lastAuthMethod = scheme
        }
    }

    private static func authMethod(fromAuthorizationHeader header: String) -> String? {
        header
            .split(whereSeparator: \.isWhitespace)
            .first
            .map(String.init)
    }

    private static func redactedAuthChallengeSummary(_ headers: [String]) -> String {
        guard !headers.isEmpty else { return "<none>" }
        return headers.map { header in
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            let scheme = trimmed.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "<unknown>"
            return "\(scheme)(\(trimmed.utf8.count) bytes)"
        }.joined(separator: ", ")
    }

}

struct RawHTTPResponse {
    let statusCode: Int
    let rawHeaders: [(String, String)]

    var isTunnelEstablished: Bool { (200...299).contains(statusCode) }

    func headers(named name: String) -> [String] {
        rawHeaders
            .filter { $0.0.lowercased() == name.lowercased() }
            .map(\.1)
    }
}

/// Bounded HTTP framing for the raw, connection-authenticated CONNECT exchange.
/// No buffer indices are changed until the entire response has been validated.
enum RawConnectResponseParser {
    static let maxResponseBytes = 65_536
    private static let crlf = Data([13, 10])
    private static let headerTerminator = Data([13, 10, 13, 10])

    /// The ceiling bounds the response, not tunnel bytes that follow a 2xx
    /// in the same read: those can exceed it and stay in `buffer`.
    static func parse(_ buffer: inout ByteBuffer) throws -> RawHTTPResponse? {
        let bytes = Data(buffer.readableBytesView.prefix(maxResponseBytes))
        guard let boundary = bytes.range(of: headerTerminator) else { return try incomplete(buffer) }
        let response = try parseHead(bytes[..<boundary.lowerBound])
        let bodyStart = boundary.upperBound
        let end: Int
        // RFC 9110 §9.3.6: any 2xx to CONNECT switches to tunnel mode at the
        // blank line, regardless of Content-Length/Transfer-Encoding.
        if response.isTunnelEstablished {
            end = bodyStart
        } else {
            let lengths = response.headers(named: "Content-Length")
            let encodings = response.headers(named: "Transfer-Encoding")
            guard lengths.count <= 1, encodings.count <= 1,
                  lengths.isEmpty || encodings.isEmpty else { throw ConnectionPoolError.invalidResponse }
            if let encoding = encodings.first {
                guard encoding.lowercased() == "chunked" else { throw ConnectionPoolError.invalidResponse }
                guard let chunkEnd = try chunkedEnd(bytes, start: bodyStart) else { return try incomplete(buffer) }
                end = chunkEnd
            } else {
                let length = try lengths.first.map { try boundedNumber($0, radix: 10) } ?? 0
                guard length <= maxResponseBytes - bodyStart else { throw ConnectionPoolError.invalidResponse }
                guard length <= bytes.count - bodyStart else { return nil }
                end = bodyStart + length
            }
        }
        buffer.moveReaderIndex(forwardBy: end)
        return response
    }

    /// More bytes can complete a response only while it is under the ceiling.
    private static func incomplete(_ buffer: ByteBuffer) throws -> RawHTTPResponse? {
        guard buffer.readableBytes < maxResponseBytes else { throw ConnectionPoolError.invalidResponse }
        return nil
    }

    private static func parseHead(_ bytes: Data) throws -> RawHTTPResponse {
        guard let text = String(data: bytes, encoding: .isoLatin1) else { throw ConnectionPoolError.invalidResponse }
        let lines = text.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(String(status[0])),
              status[1].utf8.count == 3,
              status[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let code = Int(status[1]), (100...599).contains(code),
              validFieldValue(lines[0]) else { throw ConnectionPoolError.invalidResponse }
        let headers = try lines.dropFirst().map(parseField)
        return RawHTTPResponse(statusCode: code, rawHeaders: headers)
    }

    private static func parseField(_ line: String) throws -> (String, String) {
        guard let colon = line.firstIndex(of: ":") else { throw ConnectionPoolError.invalidResponse }
        let name = String(line[..<colon])
        let value = String(line[line.index(after: colon)...])
        let punctuation = Array("!#$%&'*+-.^_`|~".utf8)
        guard !name.isEmpty, name.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || punctuation.contains(byte)
        }), validFieldValue(value) else { throw ConnectionPoolError.invalidResponse }
        return (name, value.trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
    }

    private static func validFieldValue(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value == 9 || ($0.value >= 32 && $0.value != 127) }
    }

    private static func boundedNumber(_ text: String, radix: Int) throws -> Int {
        guard !text.isEmpty else { throw ConnectionPoolError.invalidResponse }
        var number = 0
        for byte in text.utf8 {
            let digit: Int
            switch byte {
            case 48...57: digit = Int(byte - 48)
            case 65...70 where radix == 16: digit = Int(byte - 65) + 10
            case 97...102 where radix == 16: digit = Int(byte - 97) + 10
            default: throw ConnectionPoolError.invalidResponse
            }
            guard digit < radix, number <= (maxResponseBytes - digit) / radix else {
                throw ConnectionPoolError.invalidResponse
            }
            number = number * radix + digit
        }
        return number
    }

    private static func chunkedEnd(_ bytes: Data, start: Int) throws -> Int? {
        var offset = start
        while true {
            guard let line = bytes.range(of: crlf, in: offset..<bytes.count) else { return nil }
            guard let sizeLine = String(data: bytes[offset..<line.lowerBound], encoding: .isoLatin1),
                  validFieldValue(sizeLine) else { throw ConnectionPoolError.invalidResponse }
            // chunk-ext allows BWS before its `;` (RFC 9112 §7.1.1).
            let sizeText = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let digits = sizeText.reversed().drop { $0 == " " || $0 == "\t" }.reversed()
            let size = try boundedNumber(String(digits), radix: 16)
            offset = line.upperBound
            if size == 0 { return try trailersEnd(bytes, start: offset) }
            guard size <= maxResponseBytes - offset - 2 else { throw ConnectionPoolError.invalidResponse }
            guard size <= bytes.count - offset, bytes.count - offset - size >= 2 else { return nil }
            offset += size
            guard bytes[offset] == 13, bytes[offset + 1] == 10 else { throw ConnectionPoolError.invalidResponse }
            offset += 2
        }
    }

    private static func trailersEnd(_ bytes: Data, start: Int) throws -> Int? {
        var offset = start
        while let line = bytes.range(of: crlf, in: offset..<bytes.count) {
            if line.lowerBound == offset { return line.upperBound }
            guard let text = String(data: bytes[offset..<line.lowerBound], encoding: .isoLatin1) else {
                throw ConnectionPoolError.invalidResponse
            }
            let field = try parseField(text)
            guard !["content-length", "transfer-encoding"].contains(field.0.lowercased()) else {
                throw ConnectionPoolError.invalidResponse
            }
            offset = line.upperBound
        }
        return nil
    }
}
