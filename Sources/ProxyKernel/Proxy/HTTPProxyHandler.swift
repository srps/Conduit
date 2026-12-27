// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

final class HTTPProxyHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let pool: ConnectionPool
    private let connectCoordinator: CONNECTCoordinator
    private let logger: any LogSink
    /// `(isDirect, cause)` for direct/degraded routing. The cause governs log
    /// severity in failure paths: `.upstreamsUnreachable` keeps `.error`, while
    /// transient VPN flaps demote expected upstream noise to `.info`. See
    /// `docs/design-vpn-flap-resilience.md` § "Logging and Event Posture".
    private let directModeProvider: () -> (Bool, DirectModeCause)
    private let directConnectDetector: DirectConnectDetector
    private let pacRoutingEngine: PACRoutingEngine?
    private let gatewayMode: Bool
    private let authSource: String?
    private let onConnectionOpened: @Sendable (ActiveConnectionInfo) -> Void
    private let onConnectionClosed: @Sendable (UUID) -> Void
    private let onConnectionActivity: @Sendable (ConnectionActivity) -> Void
    private let onRequestCompleted: @Sendable (RequestOutcome, String?) -> Void
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    /// Shared by every handler of a listener so a storm of identical
    /// connect failures is reported once per interval, not once per request.
    private let connectFailureLog: ConnectFailureLog

    private let configProvider: () -> ProxyConfig
    private var requestHead: HTTPRequestHead?
    private var requestBody = ByteBufferAllocator().buffer(capacity: 0)
    private var requestSpool: SpooledHTTPRequestBody?
    /// Set when the body crosses into the spool. The spool itself arrives
    /// asynchronously, so chunks read before it exists must queue behind its
    /// creation instead of starting a spool of their own.
    private var spooling = false
    /// Bytes accepted for this body so far, in memory or spooled or queued.
    private var storedBodyBytes = 0
    private var requestBodyWriteFuture: EventLoopFuture<Void>?
    private var bodyTooLarge = false
    private var bodyStorageError: Error?

    init(
        pool: ConnectionPool,
        connectCoordinator: CONNECTCoordinator,
        logger: any LogSink,
        configProvider: @escaping () -> ProxyConfig,
        directModeProvider: @escaping () -> (Bool, DirectModeCause),
        directConnectDetector: DirectConnectDetector,
        pacRoutingEngine: PACRoutingEngine?,
        gatewayMode: Bool,
        authSource: String?,
        onConnectionOpened: @Sendable @escaping (ActiveConnectionInfo) -> Void,
        onConnectionClosed: @Sendable @escaping (UUID) -> Void,
        onConnectionActivity: @Sendable @escaping (ConnectionActivity) -> Void,
        onRequestCompleted: @Sendable @escaping (RequestOutcome, String?) -> Void,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        connectFailureLog: ConnectFailureLog? = nil
    ) {
        self.pool = pool
        self.connectFailureLog = connectFailureLog ?? ConnectFailureLog(logger: logger, eventSink: eventSink)
        self.connectCoordinator = connectCoordinator
        self.logger = logger
        self.eventSink = eventSink
        self.configProvider = configProvider
        self.directModeProvider = directModeProvider
        self.directConnectDetector = directConnectDetector
        self.pacRoutingEngine = pacRoutingEngine
        self.gatewayMode = gatewayMode
        self.authSource = authSource
        self.onConnectionOpened = onConnectionOpened
        self.onConnectionClosed = onConnectionClosed
        self.onConnectionActivity = onConnectionActivity
        self.onRequestCompleted = onRequestCompleted
    }

    deinit {
        requestSpool?.cleanup()
    }

    func channelInactive(context: ChannelHandlerContext) {
        abandonRequestBodyStorage()
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            requestHead = head
            resetRequestBodyState()
        case .body(var buffer):
            appendRequestBody(&buffer, context: context)
        case .end:
            guard let head = requestHead else { return }
            guard let target = HTTPRequestTarget.parse(head) else {
                writeError(status: .badRequest, message: "Invalid request target: \(SensitiveValueSanitizer.observableTarget(head.uri))", context: context)
                requestHead = nil
                resetRequestBodyState()
                return
            }
            let targetHost = target.host
            // Read pattern lists fresh on every request so config-reload changes to
            // `noProxyHosts` / `forceProxyHosts` take effect without restarting the listener.
            // Capturing these at handler construction would freeze them for the life of the
            // channel and force every reload to either restart the proxy (visible disruption)
            // or silently lie about the active routing rules.
            let currentConfig = configProvider()
            let forceProxyPatterns = currentConfig.forceProxyHosts
            let forceProxy = NoProxyMatcher.matchesAny(host: targetHost, patterns: forceProxyPatterns)
            let (isDirectMode, directCause) = directModeProvider()
            let directModeBypass = isDirectMode && directCause.routesClientTrafficDirectly
            // Only unconditional direct states bypass PAC/upstreams. VPN-connected
            // degraded states keep PAC policy active for split-DNS safety.
            let shouldEvaluatePAC = Self.shouldEvaluatePAC(isDirectMode: directModeBypass, forceProxy: forceProxy)
            requestHead = nil
            nonisolated(unsafe) let ctx = context
            finalizeRequestBody(context: ctx).whenComplete { bodyResult in
                guard ctx.channel.isActive else { return }
                let completedBody: CompletedRequestBody
                switch bodyResult {
                case .success(let body):
                    completedBody = body
                case .failure(let error):
                    // A write that failed was reported when it failed; what is
                    // left is finalizing the spool (closing its file).
                    if self.bodyStorageError == nil {
                        let target = SensitiveValueSanitizer.observableTarget(head.uri)
                        self.connectFailureLog.report(
                            "request.body_spool_failed", level: .warning, target: target, error: error,
                            message: "Could not finish storing the request body for \(target) on disk (\(error.displayDescription)); answering 500."
                        )
                    }
                    self.onRequestCompleted(.failed(.local), nil)
                    self.writeError(status: .internalServerError, message: "Request body could not be stored for replay.", context: ctx)
                        .whenComplete { _ in ctx.close(promise: nil) }
                    return
                }

                if completedBody.tooLarge {
                    self.logger.log(.warning, "Request body for \(SensitiveValueSanitizer.observableTarget(head.uri)) exceeded spool limit; rejecting.", category: .proxy)
                    self.onRequestCompleted(.failed(.local), nil)
                    completedBody.body?.cleanup()
                    self.writeError(status: .payloadTooLarge, message: "Request body exceeds configured spool limit.", context: ctx)
                        .whenComplete { _ in ctx.close(promise: nil) }
                    return
                }

            if shouldEvaluatePAC,
               let engine = self.pacRoutingEngine,
               let pacURL = target.pacURL {
                // Design note: this proxy does not provide strict HTTP/1.1 pipelined
                // response ordering. That was already true once a request entered
                // async exchange/tunnel setup; async PAC only makes the routing step
                // visibly async too. Modern clients do not pipeline, and supporting it
                // correctly would require a per-client response serializer.
                engine.decisionFuture(for: pacURL.absoluteString, host: targetHost, on: ctx.eventLoop)
                    .whenComplete { result in
                        guard ctx.channel.isActive else { return }
                        let pacPlan = Self.pacPlan(
                            for: result, config: currentConfig,
                            directFallbackAllowed: self.directFallbackAllowedByCurrentMode(),
                            host: targetHost, engine: engine
                        )
                        self.routeCompletedRequest(
                            head: head,
                            body: completedBody.body,
                            target: target,
                            context: ctx,
                            currentConfig: currentConfig,
                            forceProxyPatterns: forceProxyPatterns,
                            forceProxy: forceProxy,
                            directModeBypass: directModeBypass,
                            directCause: directCause,
                            pacPlan: pacPlan
                        )
                    }
                return
            }
            self.routeCompletedRequest(
                head: head,
                body: completedBody.body,
                target: target,
                context: ctx,
                currentConfig: currentConfig,
                forceProxyPatterns: forceProxyPatterns,
                forceProxy: forceProxy,
                directModeBypass: directModeBypass,
                directCause: directCause,
                pacPlan: .noOpinion
            )
            }
        }
    }

    private func routeCompletedRequest(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext,
        currentConfig: ProxyConfig,
        forceProxyPatterns: [String],
        forceProxy: Bool,
        directModeBypass: Bool,
        directCause: DirectModeCause,
        pacPlan: PACRoutePlan
    ) {
        let targetHost = target.host
        // The reachability shortcut applies only where PAC has no say and
        // strict mode is off; it never overrides a PAC answer, usable or
        // not (#50), and strict mode never probes proactively (#87).
        let reachabilityShortcut = !forceProxy
            && pacPlan.allowsReachabilityShortcut(strictMode: currentConfig.strictMode)
        let bypass = directModeBypass
            || NoProxyMatcher.shouldBypass(
                host: targetHost,
                patterns: currentConfig.noProxyHosts + currentConfig.implicitBypassHosts,
                forceProxy: forceProxyPatterns
            )
            || pacPlan == .direct
            || (reachabilityShortcut && cachedDirectReachable(target: target))
        let selectedUpstream = pacPlan.proxyChain.first?.endpoint ?? pool.activeUpstream() ?? "pending"
        let info = ActiveConnectionInfo(
            destination: head.uri,
            upstream: bypass ? "DIRECT" : selectedUpstream,
            method: head.method.rawValue,
            tunnel: head.method == .CONNECT
        )
        onConnectionOpened(info)
        handleRequest(
            head: head,
            body: body,
            infoID: info.id,
            target: target,
            context: context,
            bypass: bypass,
            directCause: directCause,
            pacPlan: pacPlan
        )
    }

    private struct CompletedRequestBody {
        var body: HTTPRequestBody?
        var tooLarge: Bool
    }

    private func resetRequestBodyState() {
        requestSpool?.cleanup()
        requestSpool = nil
        spooling = false
        storedBodyBytes = 0
        requestBodyWriteFuture = nil
        requestBody.clear()
        bodyTooLarge = false
        bodyStorageError = nil
    }

    private func abandonRequestBodyStorage() {
        requestBody.clear()
        spooling = false
        storedBodyBytes = 0
        bodyTooLarge = false
        bodyStorageError = nil
        let pendingWrite = requestBodyWriteFuture
        requestBodyWriteFuture = nil

        guard let pendingWrite else {
            requestSpool?.cleanup()
            requestSpool = nil
            return
        }

        pendingWrite.whenComplete { _ in
            self.requestSpool?.cleanup()
            self.requestSpool = nil
        }
    }

    private func appendRequestBody(_ buffer: inout ByteBuffer, context: ChannelHandlerContext) {
        // Body-state fields (requestBody/requestSpool/bodyTooLarge/…) are
        // loop-confined by convention; the spool path threads them through
        // future callbacks, so verify in debug builds.
        context.eventLoop.assertInEventLoop()
        guard buffer.readableBytes > 0, !bodyTooLarge else { return }

        let readableBytes = buffer.readableBytes
        let config = configProvider()
        guard storedBodyBytes + readableBytes <= config.maxSpooledBodyBytes else {
            bodyTooLarge = true
            return
        }
        storedBodyBytes += readableBytes

        if spooling {
            // Chained after the spool's creation, so by the time this runs
            // the spool is set, even when this chunk was read before it was.
            // Deciding on `requestSpool` here instead started a second spool
            // for a chunk read in the same batch as the one that crossed the
            // threshold, and the body lost everything before it.
            let chunk = buffer
            chainBodyStorage(context: context) { eventLoop in
                guard let spool = self.requestSpool else {
                    return eventLoop.makeFailedFuture(RequestBodySpoolError.spoolMissing)
                }
                return spool.append(chunk, eventLoop: eventLoop)
            }
            return
        }

        if requestBody.readableBytes + readableBytes <= config.maxBufferedBodyBytes {
            requestBody.writeBuffer(&buffer)
            return
        }

        spooling = true
        var initial = requestBody
        initial.writeBuffer(&buffer)
        let initialBody = initial
        requestBody.clear()
        // The spool keeps this reporter until it is cleaned up, so it
        // captures the log, not `self`.
        let failureLog = connectFailureLog
        chainBodyStorage(context: context) { eventLoop in
            SpooledHTTPRequestBody.create(initialBody: initialBody, eventLoop: eventLoop) { failure in
                failureLog.report(
                    "request.body_spool_cleanup_failed", level: .warning, target: "request-body-spool",
                    error: failure, message: failure.message
                )
            }.map { spool in
                self.requestSpool = spool
            }
        }
    }

    private func chainBodyStorage(
        context: ChannelHandlerContext,
        operation: @escaping @Sendable (EventLoop) -> EventLoopFuture<Void>
    ) {
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        // Taken now: a write can fail after `.end` has cleared `requestHead`.
        let target = requestHead.map { SensitiveValueSanitizer.observableTarget($0.uri) } ?? "unknown"
        nonisolated(unsafe) let ctx = context
        let previous = requestBodyWriteFuture ?? ctx.eventLoop.makeSucceededVoidFuture()
        let chained = previous.flatMap {
            operation(ctx.eventLoop)
        }
        requestBodyWriteFuture = chained
        chained.whenComplete { result in
            ctx.eventLoop.assertInEventLoop()
            switch result {
            case .success:
                if ctx.channel.isActive {
                    ctx.channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
                }
            case .failure(let error):
                // Every write queued behind a failed one fails the same
                // way; the body's first failure is the one to report.
                guard self.bodyStorageError == nil else { return }
                self.bodyStorageError = error
                self.connectFailureLog.report(
                    "request.body_spool_failed", level: .warning, target: target, error: error,
                    message: "Could not store the request body for \(target) on disk (\(error.displayDescription)); closing the client connection."
                )
                ctx.close(promise: nil)
            }
        }
    }

    private func finalizeRequestBody(context: ChannelHandlerContext) -> EventLoopFuture<CompletedRequestBody> {
        nonisolated(unsafe) let ctx = context
        let pending = requestBodyWriteFuture ?? ctx.eventLoop.makeSucceededVoidFuture()
        return pending.flatMap {
            ctx.eventLoop.assertInEventLoop()
            if let error = self.bodyStorageError {
                return ctx.eventLoop.makeFailedFuture(error)
            }
            if self.bodyTooLarge {
                let body = self.requestSpool.map { HTTPRequestBody.spooled($0) }
                self.requestSpool = nil
                self.requestBody.clear()
                return ctx.eventLoop.makeSucceededFuture(CompletedRequestBody(body: body, tooLarge: true))
            }
            if let spool = self.requestSpool {
                self.requestSpool = nil
                self.requestBody.clear()
                return spool.finalize(eventLoop: ctx.eventLoop).map {
                    CompletedRequestBody(body: $0, tooLarge: false)
                }
            }
            let body = self.requestBody.readableBytes > 0 ? HTTPRequestBody.memory(self.requestBody) : nil
            self.requestBody.clear()
            return ctx.eventLoop.makeSucceededFuture(CompletedRequestBody(body: body, tooLarge: false))
        }
    }

    /// Strict mode sent this request to the upstream, and the upstream path
    /// failed with a 502. Probe the target directly once (per host, per
    /// cooldown) and, if it answers, say that a No-proxy entry would reach it
    /// (#87). The request is not retried directly. Only a failure that says
    /// the upstream could not get there earns a hint; see
    /// `strictHintApplies(to:)`. None is probed while routing is changing
    /// under the proxy (#97): the detector decides that from the current
    /// direct-mode cause and the orchestrator's `RoutingTransitionSignal`.
    private func hintIfStrictModeTargetIsDirectlyReachable(target: HTTPRequestTarget, error: Error) {
        guard configProvider().strictMode, Self.strictHintApplies(to: error) else { return }
        let host = target.host
        let port = target.port
        let eventSink = self.eventSink
        let logger = self.logger
        directConnectDetector.probeForStrictModeHint(
            host: host, port: port, gatewayMode: gatewayMode, directModeCause: directModeProvider().1
        ) {
            let event = RuntimeEvent(
                kind: .routing,
                event: "routing.strict_direct_reachable",
                detail: "host=\(host) port=\(port) hint=add_to_no_proxy_hosts"
            )
            eventSink?(event)
            logger.log(
                .notice,
                "\(host):\(port) failed through the upstream in strict mode but answers directly. " +
                    "If it should not use the proxy, add it to No-proxy hosts. (\(event.event): \(event.detail ?? ""))",
                category: .proxy
            )
        }
    }

    /// Whether a strict-mode upstream failure may suggest a No-proxy entry.
    /// Yes for a failure that says the upstream could not reach the target:
    /// a transport failure, a timeout, a malformed answer, or the upstream
    /// answering 5xx (502/504 is how a proxy says it cannot get there, the
    /// classic internal host). No when the upstream reached a decision about
    /// the request (a 4xx such as a 403 policy deny), when authentication to
    /// it failed, and when the request never reached it: suggesting a bypass
    /// then points the user away from the real problem, or around a policy.
    static func strictHintApplies(to error: Error) -> Bool {
        // The authenticator's own failures (no saved credential, no ticket,
        // a broken exchange) come through unwrapped.
        if error is any CredentialFailureClassifying { return false }
        guard let poolError = error as? ConnectionPoolError else { return true }
        switch poolError {
        case .upstreamReturnedStatus(let status, _):
            return status >= 500
        case .authenticationUnavailable, .authenticationRejected,
             .noUpstreamsConfigured, .poolExhausted, .authHandshakeLimitExceeded,
             .bodyTooLargeForReplay, .clientClosedDuringResponse, .vpnTransitionDuringConnect,
             .connectionTrackingFull, .idleConnectionSilent, .malformedTunnelTarget, .tunnelCoordinatorReleased:
            return false
        case .invalidResponse, .streamingResponseInterrupted, .upstreamResponseTimedOut:
            return true
        }
    }

    /// Runs before `handleRequest` applies the gateway blocklist, so a
    /// blocked target is refused here too: never probed, never counted as
    /// reachable (#93).
    private func cachedDirectReachable(target: HTTPRequestTarget) -> Bool {
        directConnectDetector.shortcutReachable(host: target.host, port: target.port, gatewayMode: gatewayMode)
    }

    private func directFallbackAllowedByCurrentMode() -> Bool {
        let cause = directModeProvider().1
        return Self.directFallbackAllowed(strictMode: configProvider().strictMode, cause: cause)
    }

    package static func directFallbackAllowed(strictMode: Bool, cause: DirectModeCause) -> Bool {
        cause.allowsUnconditionalDirectRouting || !strictMode
    }

    package static func shouldEvaluatePAC(isDirectMode: Bool, forceProxy: Bool) -> Bool {
        !isDirectMode && !forceProxy
    }

    /// Replaying a body is possible even when replaying the operation is unsafe (#430). A failed dial
    /// leaves the request unsent. After acquisition use the pool's conservative method allowlist, and
    /// only for transport failures before a response reached the client.
    static func canTryNextPACRoute(method: HTTPMethod, failedBeforeExchange: Bool, error: Error) -> Bool {
        guard !(error is CancellationError), !(error is any CredentialFailureClassifying) else { return false }
        if let poolError = error as? ConnectionPoolError {
            switch poolError {
            case .invalidResponse, .upstreamResponseTimedOut:
                return ConnectionPool.isIdempotentMethod(method)
            default:
                return false
            }
        }
        if failedBeforeExchange { return true }
        return ConnectionPool.isIdempotentMethod(method) && ConnectionPool.isConnectionReset(error)
    }

    /// The routing plan for a PAC decision, shared with the SOCKS5 listener.
    /// A chain the engine answered as usable can still leave nothing to route
    /// by here (a promoted DIRECT without direct fallback); that request is
    /// reported as `pac.no_usable_route` like any other.
    package static func pacPlan(
        for result: Result<PACDecision, any Error>,
        config: ProxyConfig,
        directFallbackAllowed: Bool,
        host: String,
        engine: PACRoutingEngine
    ) -> PACRoutePlan {
        let decision: PACDecision
        let engineReported: Bool
        switch result {
        case .success(let answer):
            decision = answer
            // The engine reports every `.noUsableAnswer` it returns.
            if case .noUsableAnswer = answer { engineReported = true } else { engineReported = false }
        case .failure:
            // `decisionFuture` only ever succeeds; if that changes, a failed
            // future is an evaluation failure and fails closed like one.
            decision = .noUsableAnswer(.evaluationFailed, rejected: [])
            engineReported = false
        }
        let plan = PACRoutePlan(decision: decision, config: config, directFallbackAllowed: directFallbackAllowed)
        if case .upstreamsOnly(let reason, let rejected) = plan, !engineReported {
            engine.reportNoUsableRoute(reason, rejected: rejected, host: host)
        }
        return plan
    }

    package static func pacProxyChain(from routes: [PACRoute], config: ProxyConfig) -> [UpstreamProxy] {
        PACRoutePlan.proxyChain(from: routes, config: config)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.log(.warning, "Client-side proxy error: \(error.displayDescription)", category: .proxy)
        context.close(promise: nil)
    }

    private func handleRequest(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        infoID: UUID,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext,
        bypass: Bool,
        directCause: DirectModeCause = .none,
        pacPlan: PACRoutePlan = .noOpinion
    ) {
        if MetadataBlocklist.isBlocked(host: target.host, gatewayMode: gatewayMode) {
            logger.log(.warning, "Blocked request to \(SensitiveValueSanitizer.observableTarget(head.uri)) (metadata/loopback protection).", category: .proxy)
            onRequestCompleted(.failed(.local), nil)
            writeError(status: .forbidden, message: "Request to \(SensitiveValueSanitizer.observableTarget(head.uri)) is not allowed.", context: context)
            onConnectionClosed(infoID)
            body?.cleanup()
            return
        }

        if head.method == .CONNECT {
            body?.cleanup()
            if bypass {
                handleDirectConnect(head: head, target: target, infoID: infoID, context: context)
            } else {
                let hasDirectFallback = pacPlan.hasDirectFallback
                let upstreamFailureLevel = Self.upstreamFailureLogLevel(for: directCause)
                let onConnectionClosed = self.onConnectionClosed
                nonisolated(unsafe) let ctx = context
                connectCoordinator.establishTunnel(
                    requestHead: head,
                    clientContext: ctx,
                    proxyChain: pacPlan.proxyChain,
                    onTunnelClosed: { onConnectionClosed(infoID) }
                )
                .hop(to: ctx.eventLoop)
                .whenComplete { result in
                    switch result {
                    case .success(let tunnel):
                        // `.info`, not `.notice`: the app's ring buffer and
                        // stderr both default to `.notice`, and one line per
                        // tunnel at that level was 21 of the 22 lines in the
                        // only captured app log — 2000 entries hold well
                        // under an hour of browsing, so every warning was
                        // evicted before anyone opened the Logs window.
                        self.logger.log(.info, "CONNECT tunnel via \(tunnel.endpoint).", category: .proxy)
                        if let authMethod = tunnel.authMethod {
                            self.onConnectionActivity(ConnectionActivity(connectionID: infoID, authMethod: authMethod))
                        }
                        self.onRequestCompleted(.succeeded, tunnel.endpoint)
                    case .failure(let error):
                        if ConnectionPoolError.isVPNTransitionDuringConnect(error) || ConnectionPoolError.isConnectionTrackingFull(error)
                            || error as? ConnectionPoolError == .malformedTunnelTarget {
                            // Reported where it was decided; no DIRECT
                            // fallback, no upstream failure, no strict hint.
                            self.refuseLocally(error, context: ctx, infoID: infoID)
                        } else if hasDirectFallback, !ConnectionPoolError.isUpstreamSignInRequest(error) {
                            self.logger.log(.warning, "CONNECT via upstream failed for \(SensitiveValueSanitizer.observableTarget(head.uri)), falling back to DIRECT (PAC chain includes DIRECT).", category: .proxy)
                            self.handleDirectConnect(head: head, target: target, infoID: infoID, context: ctx)
                        } else if Self.isBenignTunnelSetupRace(error), !ctx.channel.isActive {
                            // The client hung up during the upstream dial. The
                            // inactive client channel tells this apart from an
                            // upstream socket closing mid-handshake, which
                            // raises the same error and stays loud.
                            self.logger.log(.info, "CONNECT tunnel abandoned by the client before setup completed: \(error.displayDescription)", category: .proxy)
                            self.onRequestCompleted(.failed(.client), nil)
                            self.onConnectionClosed(infoID)
                        } else {
                            let report = Self.upstreamFailureReport("upstream.tunnel_failed", level: upstreamFailureLevel, for: error)
                            let observableTarget = SensitiveValueSanitizer.observableTarget(head.uri)
                            self.connectFailureLog.report(
                                report.event, level: report.level,
                                target: observableTarget, error: error,
                                message: Self.tunnelFailureMessage(target: observableTarget, error: error)
                            )
                            self.onRequestCompleted(.failed(Self.upstreamPathFailureClass(error)), nil)
                            let status: HTTPResponseStatus = ConnectionPoolError.isUpstreamSignInRequest(error) ? .proxyAuthenticationRequired : .badGateway
                            self.writeError(status: status, message: error.displayDescription, context: ctx)
                            self.onConnectionClosed(infoID)
                            self.hintIfStrictModeTargetIsDirectlyReachable(target: target, error: error)
                        }
                    }
                }
            }
            return
        }

        if HTTPHopByHopHeaders.isUpgradeRequest(head) {
            // Protocol upgrades (WebSocket et al.) cannot ride the pooled
            // streaming exchange: after `101` the connection stops being
            // HTTP and can never return to the pool, and corporate upstream
            // proxies expect CONNECT for upgrades anyway (RFC 6455 §4.1 —
            // browsers do exactly that, and CONNECT already works). Relay
            // upgrades over a dedicated direct origin connection when policy
            // permits; otherwise refuse loudly instead of silently stripping
            // the `Upgrade` header and breaking the handshake.
            if !bypass && !directFallbackAllowedByCurrentMode() {
                logger.log(.warning, "Upgrade request for \(SensitiveValueSanitizer.observableTarget(head.uri)) needs a direct origin connection, but strict mode forbids direct routing; rejecting. WebSocket clients should use CONNECT through the upstream proxy.", category: .proxy)
                onRequestCompleted(.failed(.local), nil)
                writeError(status: .badGateway, message: "Protocol upgrades require CONNECT through the upstream proxy in strict mode.", context: context)
                onConnectionClosed(infoID)
                body?.cleanup()
                return
            }
            if !bypass {
                logger.log(.info, "Routing Upgrade request for \(SensitiveValueSanitizer.observableTarget(head.uri)) direct (upstream proxies require CONNECT for protocol upgrades).", category: .proxy)
            }
            handleUpgradeRequest(head: head, body: body, infoID: infoID, target: target, context: context)
            return
        }

        if bypass {
            handleDirectHTTP(head: head, body: body, infoID: infoID, target: target, context: context)
            return
        }

        forwardHTTP(
            head: head, body: body, infoID: infoID, target: target, context: context,
            proxies: pacPlan.proxyChain[...], directFallback: pacPlan.hasDirectFallback,
            failureLevel: Self.upstreamFailureLogLevel(for: directCause)
        )
    }

    private func forwardHTTP(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        infoID: UUID,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext,
        proxies: ArraySlice<UpstreamProxy>,
        directFallback: Bool,
        failureLevel: LogLevel
    ) {
        let clientEL = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: clientEL)
        let attempt = pool.startStreamingExchange(
            head: head,
            requestBody: body,
            clientChannel: context.channel,
            authSource: authSource,
            forcedProxy: proxies.first
        )
        // The upstream this exchange dials, fixed at selection: the pool's
        // last selection may belong to a concurrent request by the time a
        // failure is reported.
        let exchangeUpstream = attempt.upstream.map { SensitiveValueSanitizer.observableTarget($0.endpoint) }
        attempt.result
            .hop(to: clientEL)
            .whenComplete { result in
                let ctx = bound.value
                switch result {
                case .success(let exchangeResult):
                    if let authMethod = exchangeResult.authMethod {
                        self.onConnectionActivity(ConnectionActivity(connectionID: infoID, authMethod: authMethod))
                    }
                    self.onRequestCompleted(.succeeded, exchangeResult.upstream.endpoint)
                    self.onConnectionClosed(infoID)
                    body?.cleanup()
                case .failure(let error) where ConnectionPoolError.isClientClosedDuringResponse(error):
                    // The upstream answered; the client hung up before the
                    // end was written. Not an upstream failure: no 502, no
                    // DIRECT retry of a request the upstream already served,
                    // and no strict-mode hint.
                    self.connectFailureLog.report(
                        "request.client_closed", level: .info,
                        target: SensitiveValueSanitizer.observableTarget(head.uri), error: error,
                        message: "Client closed before the response from the upstream was complete.",
                        eventAtAnyLevel: true
                    )
                    self.onRequestCompleted(.failed(.client), nil)
                    self.onConnectionClosed(infoID)
                    body?.cleanup()
                case .failure(let error):
                    // The only report of this failure: the pool leaves it to
                    // its caller.
                    let observedTarget = SensitiveValueSanitizer.observableTarget(head.uri)
                    let failedUpstream = Self.attributedUpstream(exchangeUpstream, for: error)
                    let message = Self.exchangeFailureMessage(target: observedTarget, upstream: failedUpstream, error: error)
                    let remaining = proxies.dropFirst()
                    let beforeExchange = attempt.failedBeforeExchange
                    if ctx.channel.isActive, let previous = exchangeUpstream,
                       remaining.first != nil || (directFallback && self.directFallbackAllowedByCurrentMode()),
                       Self.canTryNextPACRoute(method: head.method, failedBeforeExchange: beforeExchange, error: error) {
                        let next = remaining.first.map { SensitiveValueSanitizer.observableTarget($0.endpoint) } ?? "DIRECT"
                        let event = RuntimeEvent(
                            kind: .routing, event: "routing.http_pac_retry",
                            detail: "target=\(observedTarget) upstream=\(previous) next=\(next) beforeExchange=\(beforeExchange)"
                        )
                        self.eventSink?(event)
                        self.logger.log(.warning, "\(message). Trying \(next) (\(event.event)).", category: .proxy)
                        if remaining.isEmpty {
                            self.handleDirectHTTP(head: head, body: body, infoID: infoID, target: target, context: ctx)
                        } else {
                            self.forwardHTTP(
                                head: head, body: body, infoID: infoID, target: target, context: ctx, proxies: remaining,
                                directFallback: directFallback, failureLevel: failureLevel
                            )
                        }
                    } else {
                        let report = Self.upstreamFailureReport("upstream.exchange_failed", level: failureLevel, for: error)
                        self.connectFailureLog.report(
                            report.event, level: report.level,
                            target: observedTarget, upstream: failedUpstream, error: error,
                            message: message
                        )
                        self.onRequestCompleted(.failed(Self.upstreamPathFailureClass(error)), nil)
                        if ctx.channel.isActive {
                            self.writeError(status: .badGateway, message: error.displayDescription, context: ctx)
                        }
                        self.onConnectionClosed(infoID)
                        body?.cleanup()
                        if !ConnectionPoolError.isStreamingResponseInterrupted(error) {
                            self.hintIfStrictModeTargetIsDirectlyReachable(target: target, error: error)
                        }
                    }
                }
            }
    }

    /// Refuses a direct forward of an absolute-form target the direct path
    /// would downgrade to plaintext (see `isPlaintextDirectTarget`), before
    /// anything is dialled or written. True when the request was answered.
    private func rejectedNonPlaintextDirectTarget(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        infoID: UUID,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext
    ) -> Bool {
        guard !target.isPlaintextDirectTarget else { return false }
        let scheme = target.directURL?.scheme?.lowercased() ?? "none"
        let observed = SensitiveValueSanitizer.observableTarget(head.uri)
        let event = RuntimeEvent(
            kind: .routing,
            event: "routing.direct_scheme_rejected",
            detail: "target=\(observed) scheme=\(scheme)"
        )
        eventSink?(event)
        logger.log(
            .warning,
            "Refusing to send \(scheme):// request \(observed) direct as plaintext HTTP; clients reach HTTPS origins through CONNECT. " +
                "(\(event.event): \(event.detail ?? ""))",
            category: .proxy
        )
        onRequestCompleted(.failed(.local), nil)
        writeError(
            status: .badRequest,
            message: "A \(scheme):// request cannot be forwarded directly over plaintext HTTP. Use CONNECT for HTTPS.",
            context: context
        )
        onConnectionClosed(infoID)
        body?.cleanup()
        return true
    }

    private func handleDirectHTTP(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        infoID: UUID,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext
    ) {
        if rejectedNonPlaintextDirectTarget(head: head, body: body, infoID: infoID, target: target, context: context) {
            return
        }
        guard let url = target.directURL, let directHead = target.directRequestHead(from: head) else {
            writeError(status: .badRequest, message: "Invalid direct URL for \(SensitiveValueSanitizer.observableTarget(head.uri))", context: context)
            body?.cleanup()
            onConnectionClosed(infoID)
            return
        }

        let host = url.host ?? ""
        let port = url.port ?? 80

        logger.log(.info, "DIRECT HTTP \(head.method.rawValue) \(SensitiveValueSanitizer.observableTarget(url.absoluteString))", category: .proxy)

        let clientChannel = context.channel
        let clientEL = context.eventLoop
        let logger = self.logger
        let connectFailureLog = self.connectFailureLog
        let onRequestCompleted = self.onRequestCompleted
        let onConnectionClosed = self.onConnectionClosed
        // Capture cause once for log-severity decisions in the failure handlers.
        // We snapshot here rather than re-querying inside the closures so the
        // log severity reflects the cause as of when the request started, not
        // a possibly-different cause millisecond-later if a flap fires mid-request.
        let directFailureLevel = Self.directFailureLogLevel(for: directModeProvider().1)

        directConnectWithFallback(
            host: host,
            port: port,
            clientEL: clientEL,
            channelInitializer: { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(HTTPRequestEncoder())
                    try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)))
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        )
            .whenComplete { result in
                switch result {
                case .success(let (upstream, ticket)):
                    let onError: @Sendable (Error) -> Void = { error in
                        logger.log(directFailureLevel, "Direct HTTP relay failed: \(error.displayDescription)", category: .proxy)
                        clientEL.execute {
                            if !(error is DirectHTTPResponseForwarder.ResponseCutShort) {
                                Self.writeBadGateway(error, to: clientChannel)
                            }
                        }
                        // A sweep closing the origin socket is a local
                        // retirement, not an origin failure (#161).
                        onRequestCompleted(.failed(ticket.isRetired ? .local : .origin), nil)
                        onConnectionClosed(infoID)
                        body?.cleanup()
                        upstream.close(mode: .all, promise: nil)
                    }
                    let attached = upstream.pipeline.addHandler(building: {
                        DirectHTTPResponseForwarder(
                            clientChannel: clientChannel,
                            onComplete: {
                                onRequestCompleted(.succeeded, "DIRECT")
                                onConnectionClosed(infoID)
                                body?.cleanup()
                                upstream.close(mode: .all, promise: nil)
                            },
                            onError: onError
                        )
                    })
                    attached.whenFailure(onError)
                    attached.whenSuccess {
                        var reqHead = directHead
                        HTTPHopByHopHeaders.sanitizeForwardedRequestHeaders(&reqHead.headers)
                        upstream.write(HTTPClientRequestPart.head(reqHead), promise: nil)
                        let bodyFuture = body?.writeClientBody(channel: upstream)
                            ?? upstream.eventLoop.makeSucceededVoidFuture()
                        bodyFuture.flatMap {
                            upstream.writeAndFlush(HTTPClientRequestPart.end(nil))
                        }.whenFailure { error in
                            // Closing the origin reports the failure once,
                            // through the forwarder.
                            logger.log(directFailureLevel, "Direct HTTP request write failed: \(error.displayDescription)", category: .proxy)
                            upstream.close(mode: .all, promise: nil)
                        }
                    }
                case .failure(let error) where Self.isLocalRefusal(error):
                    body?.cleanup()
                    clientEL.execute { self.refuseLocally(error, context: nil, clientChannel: clientChannel, infoID: infoID) }
                case .failure(let error):
                    let report = DirectConnectFailure.report(error, host: host, default: directFailureLevel)
                    connectFailureLog.report(
                        report.event, level: report.level,
                        target: "\(host):\(port)", error: error,
                        message: "Direct connect to \(host):\(port) failed: \(error.displayDescription)"
                    )
                    onRequestCompleted(.failed(Self.directPathFailureClass(error)), nil)
                    body?.cleanup()
                    clientEL.execute { Self.writeBadGateway(error, to: clientChannel) }
                    onConnectionClosed(infoID)
                }
            }
    }

    /// Relay an HTTP/1.1 Upgrade request (WebSocket et al.) over a dedicated
    /// direct origin connection. The upstream response decides the shape:
    /// `101 Switching Protocols` splices both pipelines into the same raw
    /// relay the direct CONNECT path uses; anything else is forwarded as a
    /// normal one-shot HTTP response and both connections close (a refused
    /// upgrade never returns to keep-alive).
    private func handleUpgradeRequest(
        head: HTTPRequestHead,
        body: HTTPRequestBody?,
        infoID: UUID,
        target: HTTPRequestTarget,
        context: ChannelHandlerContext
    ) {
        if rejectedNonPlaintextDirectTarget(head: head, body: body, infoID: infoID, target: target, context: context) {
            return
        }
        guard let url = target.directURL, let directHead = target.directRequestHead(from: head) else {
            writeError(status: .badRequest, message: "Invalid direct URL for \(SensitiveValueSanitizer.observableTarget(head.uri))", context: context)
            body?.cleanup()
            onConnectionClosed(infoID)
            return
        }

        let host = url.host ?? ""
        let port = url.port ?? 80

        logger.log(.info, "DIRECT upgrade \(head.method.rawValue) \(SensitiveValueSanitizer.observableTarget(url.absoluteString)) (Upgrade: \(head.headers["Upgrade"].joined(separator: ", ")))", category: .proxy)

        nonisolated(unsafe) let ctx = context
        let clientChannel = context.channel
        let clientEL = context.eventLoop
        let logger = self.logger
        let connectFailureLog = self.connectFailureLog
        let onRequestCompleted = self.onRequestCompleted
        let onConnectionClosed = self.onConnectionClosed
        let startedCause = directModeProvider().1
        let directFailureLevel = Self.directFailureLogLevel(for: startedCause)

        directConnectWithFallback(
            host: host,
            port: port,
            clientEL: clientEL,
            channelInitializer: { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(
                        HTTPRequestEncoder(), name: UpgradePipelineNames.upstreamEncoder)
                    try channel.pipeline.syncOperations.addHandler(
                        ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)),
                        name: UpgradePipelineNames.upstreamDecoder)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        )
            .whenComplete { result in
                switch result {
                case .success(let (upstream, _)):
                    let relay = HTTPUpgradeResponseRelay(
                        clientChannel: clientChannel,
                        targetDescription: "\(host):\(port)",
                        logger: logger,
                        failureLevel: directFailureLevel,
                        onTunnelEstablished: {
                            onRequestCompleted(.succeeded, "DIRECT")
                        },
                        onRefusedResponseComplete: {
                            onRequestCompleted(.succeeded, "DIRECT")
                            onConnectionClosed(infoID)
                            body?.cleanup()
                        },
                        onFailure: {
                            onRequestCompleted(.failed(.origin), nil)
                            onConnectionClosed(infoID)
                            body?.cleanup()
                        },
                        onTunnelClosed: { onConnectionClosed(infoID) }
                    )
                    upstream.pipeline.addHandler(relay).whenSuccess {
                        var reqHead = directHead
                        HTTPHopByHopHeaders.sanitizeForwardedUpgradeRequestHeaders(&reqHead.headers)
                        upstream.write(HTTPClientRequestPart.head(reqHead), promise: nil)
                        let bodyFuture = body?.writeClientBody(channel: upstream)
                            ?? upstream.eventLoop.makeSucceededVoidFuture()
                        bodyFuture.flatMap {
                            upstream.writeAndFlush(HTTPClientRequestPart.end(nil))
                        }.whenFailure { error in
                            logger.log(directFailureLevel, "Upgrade request write failed: \(error.displayDescription)", category: .proxy)
                            onRequestCompleted(.failed(.origin), nil)
                            onConnectionClosed(infoID)
                            body?.cleanup()
                            clientChannel.close(mode: .all, promise: nil)
                            upstream.close(mode: .all, promise: nil)
                        }
                    }
                case .failure(let error) where Self.isLocalRefusal(error):
                    body?.cleanup()
                    self.refuseLocally(error, context: ctx, infoID: infoID)
                case .failure(let error):
                    let report = DirectConnectFailure.report(error, host: host, default: directFailureLevel)
                    connectFailureLog.report(
                        report.event, level: report.level,
                        target: "\(host):\(port)", error: error,
                        message: "Direct connect for upgrade to \(host):\(port) failed: \(error.displayDescription)"
                    )
                    onRequestCompleted(.failed(Self.directPathFailureClass(error)), nil)
                    body?.cleanup()
                    self.writeError(status: .badGateway, message: error.displayDescription, context: ctx)
                    onConnectionClosed(infoID)
                }
            }
    }

    private func handleDirectConnect(
        head: HTTPRequestHead, target: HTTPRequestTarget, infoID: UUID, context: ChannelHandlerContext
    ) {
        let host = target.host
        let port = target.port
        nonisolated(unsafe) let ctx = context
        let clientEL = ctx.eventLoop
        let startedCause = directModeProvider().1
        let directFailureLevel = Self.directFailureLogLevel(for: startedCause)

        logger.log(.info, "DIRECT CONNECT to \(host):\(port)", category: .proxy)

        directConnectWithFallback(host: host, port: port, clientEL: clientEL)
            .whenComplete { result in
                switch result {
                case .success(let (upstreamChannel, _)):
                    self.attachDirectTunnel(
                        clientContext: ctx,
                        upstreamChannel: upstreamChannel,
                        target: "\(host):\(port)",
                        infoID: infoID,
                        directFailureLevel: directFailureLevel
                    )
                case .failure(let error) where Self.isLocalRefusal(error):
                    self.refuseLocally(error, context: ctx, infoID: infoID)
                case .failure(let error):
                    let report = DirectConnectFailure.report(error, host: host, default: directFailureLevel)
                    self.connectFailureLog.report(
                        report.event, level: report.level,
                        target: "\(host):\(port)", error: error,
                        message: "Direct connect to \(host):\(port) failed: \(error.displayDescription)"
                    )
                    self.onRequestCompleted(.failed(Self.directPathFailureClass(error)), nil)
                    self.writeError(status: .badGateway, message: error.displayDescription, context: ctx)
                    self.onConnectionClosed(infoID)
                }
            }
    }

    /// Connect to `host:port` with a half-open-channel guard and explicit-IPv4
    /// fallback.
    ///
    /// The default `ClientBootstrap.connect(host:port:)` goes through NIO's
    /// `HappyEyeballsConnector`, which in some VPN-on dual-stack environments
    /// returns a supposedly-active channel whose TCP state is actually
    /// half-open (`remoteAddress == nil`, `localAddress` is a link-local
    /// `fe80::…/…` IPv6). Writes to such a channel fail immediately with
    /// `ENOTCONN`, collapsing the tunnel before any byte reaches the wire —
    /// observed against Microsoft 365 CDN hosts on a corporate VPN where
    /// global IPv6 is unroutable but an IPv6 SYN slips into the "connecting"
    /// state long enough for happy-eyeballs to pick it over the IPv4 alternate.
    ///
    /// Strategy:
    /// 1. Try happy-eyeballs as usual.
    /// 2. If it succeeds but the resulting channel has `remoteAddress == nil`,
    ///    treat that as a failure: close the bogus channel and proceed to step 3.
    /// 3. Resolve `host` via `getaddrinfo(AF_INET)` ourselves, pick the first
    ///    A record, and connect to it explicitly via
    ///    `ClientBootstrap.connect(to:)` — which bypasses happy-eyeballs
    ///    and the AAAA branch entirely.
    /// 4. If no IPv4 address exists, propagate the fallback error.
    ///
    /// Hosts whose first happy-eyeballs pick is a reachable IPv4 (the common
    /// case, including internal hosts that only have A records) never
    /// trip this path — the flatMap observes a non-nil `remoteAddress` and
    /// hands the channel through with zero overhead.
    ///
    /// The connected socket is tracked for VPN migration; its ticket says
    /// whether a sweep later closed it. One whose path a VPN transition
    /// removed while it connected is closed on arrival (#156).
    private func directConnectWithFallback(
        host: String,
        port: Int,
        clientEL: EventLoop,
        channelInitializer: (@Sendable (Channel) -> EventLoopFuture<Void>)? = nil
    ) -> EventLoopFuture<(Channel, TransitionTicket)> {
        let logger = self.logger
        let gatewayMode = self.gatewayMode
        let sockets = pool.socketRegistry

        // Link-local literals get a short budget and a remembered timeout;
        // the SOCKS direct path shares this dial. See `LinkLocalConnectPolicy`.
        return LinkLocalConnectPolicy.dial(host: host, port: port, on: clientEL, eventSink: eventSink) { connectTimeout in
            let makeBootstrap: @Sendable () -> ClientBootstrap = {
                let bootstrap = ClientBootstrap(group: clientEL)
                    .resolver(AddressFamilyAwareResolver(group: clientEL))
                    .connectTimeout(connectTimeout)
                    .channelOption(ChannelOptions.tcpNoDelay, value: 1)
                if let channelInitializer {
                    return bootstrap.channelInitializer(channelInitializer)
                }
                return bootstrap
            }

            return makeBootstrap()
                .connect(host: host, port: port)
                .flatMap { upstreamChannel in
                    if upstreamChannel.remoteAddress == nil {
                        logger.log(.warning, "Half-open channel detected for \(host):\(port) (remoteAddress nil, localAddress \(String(describing: upstreamChannel.localAddress))); falling back to explicit IPv4 connect", category: .proxy)
                    }
                    return Self.applyHalfOpenFallback(
                        upstreamChannel: upstreamChannel,
                        host: host,
                        port: port,
                        on: clientEL,
                        ipv4Reconnect: { address in
                            logger.log(.info, "Half-open fallback: reconnecting to \(host):\(port) via IPv4 \(address)", category: .proxy)
                            return makeBootstrap()
                                .connect(to: address)
                        }
                    )
                }
        }
            .flatMapThrowing { channel in
                channel.assertDialed(on: clientEL)
                // DNS-rebinding guard: re-check the *resolved* peer against the
                // metadata/loopback blocklist. The pre-connect host check can't
                // see a hostname that resolves to a blocked literal. Direct path
                // only — upstream-proxy connections are operator-configured.
                if let ip = MetadataBlocklist.blockedResolvedAddress(channel.remoteAddress, gatewayMode: gatewayMode) {
                    logger.log(.warning, "Blocked direct connection to \(host):\(port): resolved to \(ip) (metadata/loopback protection).", category: .proxy)
                    channel.close(promise: nil)
                    throw MetadataBlocklist.BlockedAddressError(host: host, resolvedIP: ip)
                }
                let ticket = try sockets.register(channel, route: .direct, target: "\(host):\(port)")
                return (channel, ticket)
            }
    }

    /// A refusal decided and reported locally (a VPN transition removed the
    /// path the socket connected over, or the socket registry is full): no upstream or
    /// origin failure, no fallback, no strict-mode hint.
    static func isLocalRefusal(_ error: Error) -> Bool {
        ConnectionPoolError.isVPNTransitionDuringConnect(error) || ConnectionPoolError.isConnectionTrackingFull(error)
    }

    private func refuseLocally(_ error: Error, context: ChannelHandlerContext?, clientChannel: Channel? = nil, infoID: UUID) {
        onRequestCompleted(.failed(.local), nil)
        if let context {
            writeError(status: .badGateway, message: error.displayDescription, context: context)
        } else if let clientChannel {
            // Refused before the request was sent: a definite 502 the client
            // can retry, not an ambiguous close.
            Self.writeBadGateway(error, to: clientChannel)
        }
        onConnectionClosed(infoID)
    }

    /// Answers `error` with a 502 on the HTTP client channel, outside its
    /// handler's context. Nothing when the client already left.
    package static func writeBadGateway(_ error: Error, to clientChannel: Channel) {
        guard clientChannel.isActive else { return }
        var head = HTTPResponseHead(version: .http1_1, status: .badGateway)
        let buffer = clientChannel.allocator.buffer(string: "Conduit could not complete the request.\n\n\(error.displayDescription)")
        head.headers.add(name: "Content-Length", value: "\(buffer.readableBytes)")
        head.headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        clientChannel.write(HTTPServerResponsePart.head(head), promise: nil)
        clientChannel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
        clientChannel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
    }

    /// Half-open-guard decision, split out from `directConnectWithFallback` so
    /// it can be unit-tested without standing up a live happy-eyeballs
    /// connector. If `upstreamChannel.remoteAddress` is non-nil, we believe
    /// the TCP state is healthy and pass the channel through unchanged. If
    /// it's nil, we close the bogus channel and hand off to the caller's
    /// `ipv4Reconnect` after resolving `host` to a first-A-record
    /// `SocketAddress`.
    ///
    /// Kept `package static` (rather than `private`) so
    /// `DirectIPv4FallbackTests` can exercise both branches with
    /// `EmbeddedChannel` (nil-remoteAddress) and a loopback
    /// `ClientBootstrap` channel (non-nil remoteAddress) without duplicating
    /// the full connect flow.
    package static func applyHalfOpenFallback(
        upstreamChannel: Channel,
        host: String,
        port: Int,
        on clientEL: EventLoop,
        ipv4Reconnect: @escaping @Sendable (SocketAddress) -> EventLoopFuture<Channel>
    ) -> EventLoopFuture<Channel> {
        HalfOpenChannelFallback.apply(
            upstreamChannel: upstreamChannel,
            host: host,
            port: port,
            on: clientEL,
            ipv4Reconnect: ipv4Reconnect
        )
    }

    /// Resolve `host` to the first IPv4 `SocketAddress`. Uses `getaddrinfo`
    /// on a background queue — acceptable because we only enter this path in
    /// the rare half-open-fallback branch. An explicit 10-second timeout races
    /// the `getaddrinfo` call so a blocked system resolver (e.g. DNS server
    /// unreachable with no negative caching) cannot hang the client
    /// indefinitely. Returns a failed future (`DirectIPv4FallbackError`) if
    /// `getaddrinfo` errors, no A record exists, or the timeout fires first.
    ///
    /// `package static` so `DirectIPv4FallbackTests` can verify the
    /// getaddrinfo path against `localhost` (A-record always available) and
    /// against a deliberately-invalid host.
    package static func resolveIPv4(
        host: String,
        port: Int,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<SocketAddress> {
        HalfOpenChannelFallback.resolveIPv4(host: host, port: port, on: eventLoop)
    }

    /// Choose log severity for direct-route failures based on the cause that put
    /// us in direct mode. Expected causes (VPN off, no upstreams configured,
    /// transient flap) demote to `.info` because direct-route failures of
    /// corp-internal hosts are the *expected* outcome in those states. Only
    /// `.upstreamsUnreachable` (and the impossible `.none` case here) keep the
    /// historical `.error` severity. See Phase 2 of the design doc.
    static func directFailureLogLevel(for cause: DirectModeCause) -> LogLevel {
        cause.isExpected ? .info : .error
    }

    static func upstreamFailureLogLevel(for cause: DirectModeCause) -> LogLevel {
        cause == .transientNetworkChange ? .info : .error
    }

    /// The line for an exchange that failed through the upstream. It names
    /// the target, so a coalesced `(suppressed=N)` summary, which is keyed on
    /// the target, can be traced back to its host.
    /// Both values arrive sanitized, as the event carries them.
    static func exchangeFailureMessage(target: String, upstream: String?, error: Error) -> String {
        let via = upstream.map { " via \($0)" } ?? ""
        return "Proxy exchange for \(target)\(via) failed: \(error.displayDescription)"
    }

    /// The line for a CONNECT tunnel that failed through the upstream. It
    /// names the target for the same reason `exchangeFailureMessage` does;
    /// the failure may have crossed several upstreams in the chain, so it
    /// names none. `target` arrives sanitized, as the event carries it.
    static func tunnelFailureMessage(target: String, error: Error) -> String {
        "CONNECT tunnel to \(target) failed: \(error.displayDescription)"
    }

    /// The upstream a failed exchange is attributed to. A pool-exhausted or
    /// handshake-limited request was refused locally and never dialed the
    /// selected upstream, so it names none (see `upstreamFailureReport`).
    static func attributedUpstream(_ upstream: String?, for error: Error) -> String? {
        if ConnectionPoolError.isPoolExhausted(error) || ConnectionPoolError.isAuthHandshakeLimitExceeded(error) { return nil }
        return upstream
    }

    /// Records a connect failure as an event and then as the log line derived
    /// from it. A failure logged at `.info` is expected (direct mode off-VPN,
    /// a memo repeat, a transient path change) and stays out of the event
    /// stream, which the popover shows.
    ///
    /// `heldBack` is what a `ConnectFailureLog` window counted instead of
    /// reporting; the event and the line both carry it.
    static func reportConnectFailure(
        _ event: String?,
        level: LogLevel,
        target: String,
        upstream: String? = nil,
        error: Error,
        message: String,
        logger: any LogSink,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        eventAtAnyLevel: Bool = false,
        kind: ConnectFailureKind? = nil,
        heldBack: HeldBackConnectFailures? = nil
    ) {
        if let event, eventAtAnyLevel || level >= .warning {
            // `upstream=` precedes `reason=`, whose value may hold spaces.
            var detail = "target=\(target)"
            if let upstream { detail += " upstream=\(upstream)" }
            detail += " reason=\(error.displayDescription)"
            if let kind { detail += " kind=\(kind.rawValue)" }
            if let heldBack {
                detail += " suppressed=\(heldBack.count) windowSeconds=\(heldBack.windowSeconds)"
                detail += " lastAt=\(String(format: "%.3f", heldBack.lastAt.timeIntervalSince1970)) lastSecondsAgo=\(heldBack.lastSecondsAgo)"
                if heldBack.isSummary { detail += " summary=true" }
            }
            eventSink?(RuntimeEvent(kind: .connection, event: event, detail: detail))
        }
        var line = message
        if let heldBack {
            let summary = heldBack.isSummary ? "summary: " : ""
            line += " (\(summary)suppressed=\(heldBack.count) in the last \(heldBack.windowSeconds)s, last \(heldBack.lastSecondsAgo)s ago)"
        }
        logger.log(level, line, category: .proxy)
    }

    /// What a failure on the upstream path reports. A pool-exhausted or
    /// handshake-limited request never reached the upstream: it is a local
    /// refusal, so it neither gets the upstream's failure event nor the
    /// level the direct-mode cause assigns to upstream failures (a transient
    /// path change demotes those to info; a cap hit is loud regardless).
    /// Exhaustion reports as `connection.pool_exhausted`; the limiter
    /// already emits `auth.handshake_rejected` for its own refusals. A
    /// connection a VPN-transition sweep closed logs at `.info` only.
    static func upstreamFailureReport(
        _ event: String, level: LogLevel, for error: Error
    ) -> (event: String?, level: LogLevel) {
        if ConnectionPoolError.isPoolExhausted(error) { return ("connection.pool_exhausted", .error) }
        if ConnectionPoolError.isAuthHandshakeLimitExceeded(error) { return (nil, .error) }
        // The VPN-transition sweep closed it on purpose and counted it in
        // `vpn.tunnels_migrated` (#148); the upstream did nothing wrong.
        if ConnectionPoolError.isVPNTransitionDuringConnect(error) { return (nil, .info) }
        // Refused and reported by the transition registry (#156).
        if ConnectionPoolError.isConnectionTrackingFull(error) { return (nil, .info) }
        return (event, level)
    }

    /// Whose failure a request on the upstream path was. A pool-exhausted or
    /// handshake-limited request never reached the upstream (see
    /// `upstreamFailureReport`); everything else is the upstream's.
    static func upstreamPathFailureClass(_ error: Error) -> RequestFailureClass {
        ConnectionPoolError.isLocalNonUpstreamFailure(error) ? .local : .upstream
    }

    /// Whose failure a direct connect was. The origin's, unless the
    /// rebinding guard refused the resolved peer.
    static func directPathFailureClass(_ error: Error) -> RequestFailureClass {
        error is MetadataBlocklist.BlockedAddressError ? .local : .origin
    }

    private func attachDirectTunnel(
        clientContext: ChannelHandlerContext,
        upstreamChannel: Channel,
        target: String,
        infoID: UUID,
        directFailureLevel: LogLevel
    ) {
        let clientChannel = clientContext.channel
        let logger = self.logger
        let onRequestCompleted = self.onRequestCompleted
        let onConnectionClosed = self.onConnectionClosed

        // Edge (and Chromium in general) happily reset the CONNECT while we're
        // still waiting on the upstream TCP connect — connectTimeout is 10s, and
        // a user navigating away or the kernel dropping the TCP half-open is
        // plenty to close the client socket by the time we get here. Splicing a
        // tunnel into a dead pipeline yields `ChannelPipelineError.notFound`
        // (surfaced as the opaque "ChannelPipelineError error 1" in logs) and
        // leaks the upstream channel. Short-circuit on the fast path.
        guard clientChannel.isActive else {
            // The client went away; nothing failed on our side.
            logger.log(.info, "Direct tunnel to \(target): client closed before upstream ready; discarding.", category: .proxy)
            upstreamChannel.close(mode: .all, promise: nil)
            onRequestCompleted(.failed(.client), nil)
            onConnectionClosed(infoID)
            return
        }

        var responseHead = HTTPResponseHead(version: .http1_1, status: .ok)
        responseHead.headers.add(name: "Content-Length", value: "0")

        clientContext.write(wrapOutboundOut(.head(responseHead)), promise: nil)
        clientContext.writeAndFlush(wrapOutboundOut(.end(nil)))
            .flatMap {
                // Typed handlers must leave before the decoder so its
                // leftover raw bytes can never reach a typed unwrap.
                clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverExpectContinue)
            }
            .flatMap {
                clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverHandler)
            }
            .flatMap {
                clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverEncoder)
            }
            .flatMap { () -> EventLoopFuture<Void> in
                let clientRelay = DirectTunnelRelay(peer: upstreamChannel, onClose: { onConnectionClosed(infoID) })
                let upstreamRelay = DirectTunnelRelay(peer: clientChannel)
                return clientChannel.pipeline.addHandler(clientRelay).flatMap {
                    upstreamChannel.pipeline.addHandler(upstreamRelay)
                }
            }
            .flatMap {
                // Removal synchronously releases CONNECT's buffered raw bytes.
                // Both relays must be ready and every typed handler gone first.
                clientChannel.pipeline.removeHandler(name: ProxyPipelineNames.serverDecoder)
            }
            .whenComplete { result in
                switch result {
                case .success:
                    onRequestCompleted(.succeeded, "DIRECT")
                case .failure(let error):
                    // A pipeline lookup failure here means the client-side pipeline
                    // was torn down mid-setup (browser disconnected, TCP reset, or
                    // the listener recycled out from under us). That's an expected
                    // race in direct mode — log it at the cause-derived severity
                    // rather than `.error` so the UI doesn't flag a VPN-off
                    // session as broken.
                    let level: LogLevel = Self.isBenignTunnelSetupRace(error) ? directFailureLevel : .error
                    logger.log(level, "Direct tunnel to \(target) aborted during setup: \(error.displayDescription)", category: .proxy)
                    clientChannel.close(mode: .all, promise: nil)
                    upstreamChannel.close(mode: .all, promise: nil)
                    onRequestCompleted(.failed(Self.isBenignTunnelSetupRace(error) ? .client : .local), nil)
                    onConnectionClosed(infoID)
                }
            }
    }

    /// True when the tunnel-setup error looks like "client went away before we
    /// finished splicing", i.e. one of the two pipeline-lookup failures from
    /// `removeHandler(name:)` on a torn-down pipeline, or a closed-channel I/O
    /// failure on the inline write of the 200 response. The distinction matters
    /// because these races happen in normal direct-mode operation (Edge closes
    /// CONNECT tunnels aggressively) and shouldn't pollute the error stream.
    static func isBenignTunnelSetupRace(_ error: Error) -> Bool {
        if let pipelineError = error as? ChannelPipelineError {
            switch pipelineError {
            case .notFound, .alreadyRemoved: return true
            }
        }
        if let channelError = error as? ChannelError {
            switch channelError {
            case .ioOnClosedChannel, .alreadyClosed, .eof: return true
            default: return false
            }
        }
        return false
    }

    @discardableResult
    private func writeError(status: HTTPResponseStatus, message: String, context: ChannelHandlerContext) -> EventLoopFuture<Void> {
        var head = HTTPResponseHead(version: .http1_1, status: status)
        let content = "Conduit could not complete the request.\n\n\(message)"
        var buffer = context.channel.allocator.buffer(capacity: content.utf8.count)
        buffer.writeString(content)
        head.headers.add(name: "Content-Length", value: "\(buffer.readableBytes)")
        head.headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        return context.writeAndFlush(wrapOutboundOut(.end(nil)))
    }
}

enum UpgradePipelineNames {
    static let upstreamEncoder = "upgradeUpstreamEncoder"
    static let upstreamDecoder = "upgradeUpstreamDecoder"
}

/// Upstream-side handler for a relayed HTTP/1.1 Upgrade exchange.
///
/// Lives on the dedicated origin connection's pipeline behind the HTTP
/// client codec. On `101 Switching Protocols` it delivers the response head
/// to the client and performs the pipeline splice (client first, then
/// upstream — the client's HTTP encoder must be gone before raw upstream
/// bytes can be relayed at it). On any other status it forwards the refusal
/// as a one-shot HTTP response and closes both connections.
///
/// Splice ordering on the upstream side is load-bearing: this handler must
/// remove *itself* before the `ByteToMessageHandler`, because the decoder's
/// `.forwardBytes` leftovers (frames the origin sent immediately after the
/// 101) are delivered to the next inbound handler — which must be the raw
/// `DirectTunnelRelay`, not this typed handler.
final class HTTPUpgradeResponseRelay: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart

    private enum State {
        case awaitingHead
        case splicing
        case forwardingRefusal
        case done
    }

    private let clientChannel: Channel
    private let targetDescription: String
    private let logger: any LogSink
    private let failureLevel: LogLevel
    private let onTunnelEstablished: @Sendable () -> Void
    private let onRefusedResponseComplete: @Sendable () -> Void
    private let onFailure: @Sendable () -> Void
    private let onTunnelClosed: @Sendable () -> Void
    private var state: State = .awaitingHead

    init(
        clientChannel: Channel,
        targetDescription: String,
        logger: any LogSink,
        failureLevel: LogLevel,
        onTunnelEstablished: @escaping @Sendable () -> Void,
        onRefusedResponseComplete: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable () -> Void,
        onTunnelClosed: @escaping @Sendable () -> Void
    ) {
        self.clientChannel = clientChannel
        self.targetDescription = targetDescription
        self.logger = logger
        self.failureLevel = failureLevel
        self.onTunnelEstablished = onTunnelEstablished
        self.onRefusedResponseComplete = onRefusedResponseComplete
        self.onFailure = onFailure
        self.onTunnelClosed = onTunnelClosed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch (state, part) {
        case (.awaitingHead, .head(let head)) where head.status == .switchingProtocols:
            splice(responseHead: head, context: context)
        case (.awaitingHead, .head(let head)):
            state = .forwardingRefusal
            var sanitized = head
            HTTPHopByHopHeaders.sanitizeForwardedResponseHeaders(&sanitized.headers)
            // A refused upgrade never returns this client connection to
            // keep-alive: the client asked to leave HTTP and we are about to
            // close, so say so explicitly.
            sanitized.headers.replaceOrAdd(name: "Connection", value: "close")
            clientChannel.write(HTTPServerResponsePart.head(sanitized), promise: nil)
        case (.forwardingRefusal, .body(let body)):
            clientChannel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(body)), promise: nil)
        case (.forwardingRefusal, .end(let trailers)):
            state = .done
            let upstreamChannel = context.channel
            let onRefusedResponseComplete = self.onRefusedResponseComplete
            let client = clientChannel
            clientChannel.writeAndFlush(HTTPServerResponsePart.end(trailers)).whenComplete { _ in
                onRefusedResponseComplete()
                client.close(mode: .all, promise: nil)
                upstreamChannel.close(mode: .all, promise: nil)
            }
        case (.splicing, .end), (.splicing, .body), (.done, _):
            // The decoder may emit the 101's `.end` (and nothing else) while
            // the splice futures are still in flight; ignore it.
            break
        case (.awaitingHead, .body), (.awaitingHead, .end), (.forwardingRefusal, .head), (.splicing, .head):
            logger.log(failureLevel, "Unexpected HTTP part during upgrade relay to \(targetDescription); aborting.", category: .proxy)
            failAndClose(context: context)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.log(failureLevel, "Upgrade relay to \(targetDescription) failed: \(error.displayDescription)", category: .proxy)
        failAndClose(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if state == .awaitingHead || state == .forwardingRefusal {
            logger.log(failureLevel, "Origin closed during upgrade handshake with \(targetDescription).", category: .proxy)
            failAndClose(context: context)
        }
        context.fireChannelInactive()
    }

    private func failAndClose(context: ChannelHandlerContext) {
        guard state != .done else { return }
        state = .done
        onFailure()
        context.close(promise: nil)
        let client = clientChannel
        clientChannel.eventLoop.execute {
            client.close(mode: .all, promise: nil)
        }
    }

    private func splice(responseHead: HTTPResponseHead, context: ChannelHandlerContext) {
        state = .splicing
        var sanitized = responseHead
        HTTPHopByHopHeaders.sanitizeForwardedUpgradeResponseHeaders(&sanitized.headers)

        // Ordering invariant: no raw byte may ever be written through a
        // pipeline that still has an HTTP codec installed (NIO's encoders
        // fatal-error on type mismatch — caught by the ASan soak before
        // landing). Two directions, one rule each:
        //
        //   client→upstream: the upstream HTTPRequestEncoder must be gone
        //   before the client can possibly send a frame. The client cannot
        //   send until it has SEEN the 101 — so all upstream-side surgery
        //   happens BEFORE the 101 is released to the client, with the
        //   upstream relay paused (bounded buffer) so early origin frames
        //   wait.
        //
        //   upstream→client: the client HTTPResponseEncoder must be gone
        //   before any raw origin byte is relayed at the client. The paused
        //   upstream relay holds origin frames (and the decoder's leftover
        //   bytes) until client-side surgery completes; resume flushes them.
        //
        // While either decoder remains installed, post-upgrade bytes are
        // safe: both NIO HTTP decoders enter upgrade mode after a 101/
        // upgrade request and buffer instead of parsing, delivering the
        // bytes raw on removal (`.forwardBytes`).
        let upstreamRelay = DirectTunnelRelay(peer: clientChannel, startPaused: true)

        // Defer one tick: the decoder delivers the 101's `.head` and `.end`
        // in the same read burst. The chain below removes this handler from
        // the pipeline, and if that completes inline (same-loop pipeline ops
        // do), the burst's trailing `.end` would land on the raw-typed relay
        // and fatal-error. After this tick the decoder is in upgrade mode
        // and emits nothing but leftover raw bytes on removal.
        nonisolated(unsafe) let ctx = context
        let sanitizedHead = sanitized
        context.eventLoop.execute {
            self.runSpliceChain(
                context: ctx,
                upstreamRelay: upstreamRelay,
                sanitizedHead: sanitizedHead
            )
        }
    }

    private func runSpliceChain(
        context: ChannelHandlerContext,
        upstreamRelay: DirectTunnelRelay,
        sanitizedHead: HTTPResponseHead
    ) {
        let sanitized = sanitizedHead
        let upstreamChannel = context.channel
        let client = clientChannel
        let onTunnelEstablished = self.onTunnelEstablished
        let onTunnelClosed = self.onTunnelClosed
        let logger = self.logger
        let failureLevel = self.failureLevel
        let targetDescription = self.targetDescription

        context.pipeline.addHandler(upstreamRelay)
            .flatMap {
                // Self before decoder: leftovers must land on the raw relay.
                upstreamChannel.pipeline.removeHandler(self)
            }
            .flatMap {
                upstreamChannel.pipeline.removeHandler(name: UpgradePipelineNames.upstreamDecoder)
            }
            .flatMap {
                upstreamChannel.pipeline.removeHandler(name: UpgradePipelineNames.upstreamEncoder)
            }
            .flatMap {
                // Upstream side is fully raw (and paused); release the 101.
                client.writeAndFlush(HTTPServerResponsePart.head(sanitized))
            }
            .hop(to: client.eventLoop)
            .flatMap {
                client.pipeline.removeHandler(name: ProxyPipelineNames.serverHandler)
            }
            .flatMap {
                client.pipeline.removeHandler(name: ProxyPipelineNames.serverEncoder)
            }
            .flatMap {
                client.pipeline.removeHandler(name: ProxyPipelineNames.serverExpectContinue)
            }
            .flatMap {
                client.pipeline.addHandler(DirectTunnelRelay(peer: upstreamChannel, onClose: onTunnelClosed))
            }
            .flatMap {
                // Decoder last: its leftover bytes (frames the client sent
                // after the 101 while surgery was in flight) land on the
                // relay just installed — every typed handler is gone by now.
                client.pipeline.removeHandler(name: ProxyPipelineNames.serverDecoder)
            }
            .hop(to: upstreamChannel.eventLoop)
            .whenComplete { result in
                // `state` and the paused relay are upstream-loop-confined.
                upstreamChannel.eventLoop.assertInEventLoop()
                switch result {
                case .success:
                    upstreamRelay.resumeForwarding()
                    self.state = .done
                    onTunnelEstablished()
                case .failure(let error):
                    self.state = .done
                    let level: LogLevel = HTTPProxyHandler.isBenignTunnelSetupRace(error) ? failureLevel : .error
                    logger.log(level, "Upgrade splice to \(targetDescription) aborted: \(error.displayDescription)", category: .proxy)
                    self.onFailure()
                    client.close(mode: .all, promise: nil)
                    upstreamChannel.close(mode: .all, promise: nil)
                }
            }
    }
}

/// Confined to the origin channel's loop and deliberately not `Sendable`: the compiler warns about a completion that
/// would carry it to another loop, and `scripts/check-handler-isolation.py` fails on that warning. Add it with
/// `ChannelPipeline.addHandler(building:)`.
package final class DirectHTTPResponseForwarder: ChannelInboundHandler {
    package typealias InboundIn = HTTPClientResponsePart

    /// The response failed after its head reached the client: no error
    /// response can follow, so the forwarder has closed the client.
    struct ResponseCutShort: Error, CustomStringConvertible {
        let underlying: Error
        var description: String { "the response was cut short: \(underlying.displayDescription)" }
    }

    private let clientChannel: Channel
    private let onComplete: () -> Void
    private let onError: (Error) -> Void
    private var backpressure: HTTPResponseBackpressureController?
    /// The client has the response head.
    private var headForwarded = false
    /// `.end` arrived, or the failure was reported: report nothing more.
    private var settled = false

    package init(clientChannel: Channel, onComplete: @escaping () -> Void, onError: @escaping (Error) -> Void) {
        self.clientChannel = clientChannel
        self.onComplete = onComplete
        self.onError = onError
    }

    package func handlerAdded(context: ChannelHandlerContext) {
        let controller = HTTPResponseBackpressureController(
            clientChannel: clientChannel,
            upstreamChannel: context.channel
        )
        backpressure = controller
        controller.install()
    }

    package func handlerRemoved(context: ChannelHandlerContext) {
        backpressure?.complete()
        backpressure = nil
    }

    package func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            headForwarded = true
            var sanitized = head
            HTTPHopByHopHeaders.sanitizeForwardedResponseHeaders(&sanitized.headers)
            if let backpressure {
                backpressure.write(.head(sanitized), flush: false, upstreamContext: context)
            } else {
                clientChannel.write(HTTPServerResponsePart.head(sanitized), promise: nil)
            }
        case .body(let body):
            if let backpressure {
                backpressure.write(.body(.byteBuffer(body)), flush: true, upstreamContext: context)
            } else {
                clientChannel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(body)), promise: nil)
            }
        case .end(let trailers):
            settled = true
            let written = if let backpressure {
                backpressure.write(.end(trailers), flush: true, upstreamContext: context)
            } else {
                clientChannel.writeAndFlush(HTTPServerResponsePart.end(trailers))
            }
            // The client write completes on the client channel's loop. Handler state is confined to this loop, where
            // `handlerRemoved` runs too (the pool's streamed finish, cc3a4d3). `assumeIsolated` accepts only a future
            // of this loop, in release builds too, so the hop cannot be dropped and still run.
            written.hop(to: context.eventLoop).assumeIsolated().whenComplete { result in
                self.backpressure?.complete()
                if case .failure(let error) = result {
                    self.onError(error)
                    return
                }
                self.onComplete()
            }
        }
    }

    package func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        fail(error)
    }

    /// The origin socket closed before `.end`: the origin hung up, or a VPN
    /// transition sweep closed it (#156). Either way the client must hear.
    package func channelInactive(context: ChannelHandlerContext) {
        fail(ChannelError.eof)
        context.fireChannelInactive()
    }

    private func fail(_ error: Error) {
        guard !settled else { return }
        settled = true
        backpressure?.complete()
        guard headForwarded else { return onError(error) }
        clientChannel.close(mode: .all, promise: nil)
        onError(ResponseCutShort(underlying: error))
    }
}

private final class DirectTunnelRelay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let peer: Channel
    let onClose: (() -> Void)?

    /// Paused mode (upgrade splice): inbound bytes are buffered (bounded)
    /// until `resumeForwarding()` releases them, so frames the peer sends
    /// during pipeline surgery never reach a channel that still has an HTTP
    /// codec installed. All access is on this handler's channel event loop.
    private var paused: Bool
    private var pausedBuffer: [ByteBuffer] = []
    private var pausedBytes = 0
    private static let maxPausedBytes = 1 << 20

    init(peer: Channel, startPaused: Bool = false, onClose: (() -> Void)? = nil) {
        self.peer = peer
        self.paused = startPaused
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buf = unwrapInboundIn(data)
        if paused {
            pausedBytes += buf.readableBytes
            guard pausedBytes <= Self.maxPausedBytes else {
                // Bound everything: a peer flooding during the (millisecond)
                // splice window doesn't get unbounded memory.
                peer.close(mode: .all, promise: nil)
                context.close(promise: nil)
                return
            }
            pausedBuffer.append(buf)
            return
        }
        peer.writeAndFlush(buf, promise: nil)
        if !peer.isWritable {
            context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        }
    }

    /// Must be called on this handler's channel event loop.
    func resumeForwarding() {
        guard paused else { return }
        paused = false
        let buffered = pausedBuffer
        pausedBuffer.removeAll()
        pausedBytes = 0
        for buf in buffered {
            peer.writeAndFlush(buf, promise: nil)
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            peer.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose?()
        gracefulClosePeer()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        gracefulClosePeer()
        context.close(promise: nil)
    }

    private func gracefulClosePeer() {
        let peer = self.peer
        guard peer.isActive else {
            peer.close(mode: .all, promise: nil)
            return
        }
        // Write 0 bytes then flush; the future fires when all previously-queued writes
        // have been dispatched to the kernel send buffer. Then close cleanly.
        peer.writeAndFlush(peer.allocator.buffer(capacity: 0)).whenComplete { _ in
            peer.close(mode: .all, promise: nil)
        }
    }
}
