// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix

/// Scope of a `ConnectionPool.closeAll` operation.
///
/// Designed to support the VPN-flap-resilience design (`docs/design-vpn-flap-resilience.md`):
/// control-plane transitions (direct-mode flips, listener recycling) must NOT close active
/// upstream channels, because macOS preserves their TCP state across VPN flaps and the kernel
/// will resume delivery once the path returns. Only explicit shutdown and a confirmed VPN
/// disconnect that routes DIRECT (#148: the channels left with the VPN) call `.all`.
package enum CloseScope: Sendable, Equatable {
    /// Close only idle pooled connections (those not currently in use). Preserves
    /// every connection that is mid-exchange or marked as a dedicated CONNECT tunnel.
    /// Use when recycling control-plane state without disturbing active streams.
    case idleOnly

    /// Close all pooled connections except dedicated CONNECT tunnels. Use for
    /// proxy-config restart paths where the listener identity changes but in-flight
    /// tunnels (HTTPS streams owned by the client side) should ride out the change.
    case allButDedicated

    /// Close every connection in the pool, including dedicated CONNECT tunnels.
    /// Use only for final shutdown / process termination paths, and for a
    /// confirmed VPN disconnect that routes DIRECT (#148).
    case all
}

package enum ConnectionPoolError: Error, LocalizedError, Equatable {
    case noUpstreamsConfigured
    case authenticationUnavailable
    case authenticationRejected
    case invalidResponse
    case poolExhausted
    case bodyTooLargeForReplay
    case authHandshakeLimitExceeded
    case streamingResponseInterrupted
    /// The pool or the VPN sweep closed the connection. Once a response
    /// has started, even a local failure must cut the downstream stream.
    case exchangeRetired(responseStarted: Bool)
    /// The upstream delivered the whole response, but the client had closed
    /// before its end could be written. A client hang-up, not an upstream
    /// failure.
    case clientClosedDuringResponse
    case upstreamResponseTimedOut
    /// A health check got no answer on a connection that had sat idle. The socket may have died
    /// without a word, so this says nothing about the upstream; the check retries on a fresh one.
    case idleConnectionSilent
    case upstreamReturnedStatus(Int, target: String)
    /// A confirmed VPN transition swept the pool while this connection was
    /// being dialed or used, and closed it (#148). Local: the upstream did
    /// nothing wrong, and the exchange is not retried on a fresh upstream
    /// connection, since routing may have left the upstream.
    case vpnTransitionDuringConnect
    /// The runtime's transition registry is full, so the connection could
    /// not be tracked for VPN migration and was closed (#156). Local.
    case connectionTrackingFull
    /// The tunnel's target holds a space, a control or a non-ASCII byte, so it
    /// was not written into a CONNECT (`TunnelAuthority.isWritable`). Local:
    /// no upstream was dialled.
    case malformedTunnelTarget
    /// The CONNECT coordinator was released while the tunnel's dial was in
    /// flight, so the dialed connection was closed unused. Local: the
    /// upstream was never asked.
    case tunnelCoordinatorReleased
    /// The client disconnected before the new socket could send CONNECT (#436).
    case tunnelClientClosed

    package var errorDescription: String? {
        switch self {
        case .noUpstreamsConfigured:
            return "No upstream proxy servers are enabled."
        case .authenticationUnavailable:
            return "Proxy credentials are unavailable."
        case .authenticationRejected:
            return "The upstream proxy rejected authentication."
        case .invalidResponse:
            return "The upstream proxy returned an invalid response."
        case .poolExhausted:
            return "Maximum upstream connections reached."
        case .bodyTooLargeForReplay:
            return "Request body too large to replay for proxy authentication."
        case .authHandshakeLimitExceeded:
            return "Too many proxy authentication handshakes are already pending."
        case .streamingResponseInterrupted:
            return "The upstream response stream ended after client response forwarding began."
        case .exchangeRetired:
            return "Conduit retired the connection during the HTTP exchange."
        case .clientClosedDuringResponse:
            return "The client closed its connection before the response was complete."
        case .upstreamResponseTimedOut:
            return "Timed out waiting for the upstream proxy to respond."
        case .idleConnectionSilent:
            return "Timed out waiting for the upstream proxy to respond on an idle connection."
        case .upstreamReturnedStatus(let statusCode, let target):
            return "The upstream proxy returned HTTP \(statusCode) for \(SensitiveValueSanitizer.observableTarget(target))."
        case .vpnTransitionDuringConnect:
            return "A VPN transition closed the upstream connection; retry the request."
        case .connectionTrackingFull:
            return OutboundSocketRegistry.fullMessage
        case .malformedTunnelTarget:
            return "The tunnel's target holds a space, a control character or a non-ASCII byte."
        case .tunnelCoordinatorReleased:
            return "The proxy stopped before the tunnel could be set up."
        case .tunnelClientClosed:
            return "The client disconnected before the tunnel could be set up."
        }
    }

    package static func isAuthHandshakeLimitExceeded(_ error: Error) -> Bool {
        if case ConnectionPoolError.authHandshakeLimitExceeded = error {
            return true
        }
        return false
    }

    package static func isPoolExhausted(_ error: Error) -> Bool {
        if case ConnectionPoolError.poolExhausted = error {
            return true
        }
        return false
    }

    package static func isLocalNonUpstreamFailure(_ error: Error) -> Bool {
        isAuthHandshakeLimitExceeded(error) || isPoolExhausted(error) || isVPNTransitionDuringConnect(error) || isExchangeRetired(error)
            || isConnectionTrackingFull(error) || isIdleConnectionSilent(error) || error as? ConnectionPoolError == .malformedTunnelTarget
            || error as? ConnectionPoolError == .tunnelCoordinatorReleased || error as? ConnectionPoolError == .tunnelClientClosed
    }

    package static func isUpstreamResponseTimedOut(_ error: Error) -> Bool {
        if case ConnectionPoolError.upstreamResponseTimedOut = error {
            return true
        }
        return false
    }

    /// A 407 passed on under `AuthenticationMode.none`: the client hears 407, not 502.
    package static func isUpstreamSignInRequest(_ error: Error) -> Bool {
        if case .upstreamReturnedStatus(407, _)? = error as? ConnectionPoolError { return true }
        return false
    }

    /// The upstream replied to a CONNECT with an error status. It works, whatever it refused (decision 0075).
    package static func isErrorReply(_ error: Error) -> Bool {
        if case .upstreamReturnedStatus? = error as? ConnectionPoolError { return true }
        return false
    }

    /// The upstream answered, with a status or with bytes that did not frame: whatever else it says, it is not silence.
    package static func isUpstreamAnswer(_ error: Error) -> Bool {
        switch error as? ConnectionPoolError {
        case .upstreamReturnedStatus, .authenticationRejected, .invalidResponse: return true
        default: return false
        }
    }

    package static func isIdleConnectionSilent(_ error: Error) -> Bool {
        if case ConnectionPoolError.idleConnectionSilent = error {
            return true
        }
        return false
    }

    package static func isConnectionTrackingFull(_ error: Error) -> Bool {
        if case ConnectionPoolError.connectionTrackingFull = error {
            return true
        }
        return false
    }

    package static func isVPNTransitionDuringConnect(_ error: Error) -> Bool {
        if case ConnectionPoolError.vpnTransitionDuringConnect = error {
            return true
        }
        return false
    }

    package static func isClientClosedDuringResponse(_ error: Error) -> Bool {
        if case ConnectionPoolError.clientClosedDuringResponse = error {
            return true
        }
        return false
    }

    static func isExchangeRetired(_ error: Error) -> Bool {
        if case ConnectionPoolError.exchangeRetired = error { return true }
        return false
    }

    package static func isStreamingResponseInterrupted(_ error: Error) -> Bool {
        switch error as? ConnectionPoolError {
        case .streamingResponseInterrupted, .exchangeRetired(responseStarted: true): return true
        default: return false
        }
    }
}

package struct UpstreamExchangeResponse {
    package var head: HTTPResponseHead
    package var body: ByteBuffer
    package var upstream: UpstreamProxy
    package var authMethod: String?

    package init(
        head: HTTPResponseHead,
        body: ByteBuffer,
        upstream: UpstreamProxy,
        authMethod: String? = nil
    ) {
        self.head = head
        self.body = body
        self.upstream = upstream
        self.authMethod = authMethod
    }
}

package struct StreamingExchangeResult {
    package var upstream: UpstreamProxy
    package var keepAlive: Bool
    package var authMethod: String?

    package init(upstream: UpstreamProxy, keepAlive: Bool, authMethod: String? = nil) {
        self.upstream = upstream
        self.keepAlive = keepAlive
        self.authMethod = authMethod
    }
}

/// An exchange in flight and the upstream it was given; `nil` only when no
/// upstream is enabled, and then `result` fails with `noUpstreamsConfigured`.
package struct StreamingExchangeAttempt {
    package let upstream: UpstreamProxy?
    package let result: EventLoopFuture<StreamingExchangeResult>
    // An idle connection can belong to another loop. Once acquired, even a failed first write may
    // have sent bytes. Only a failed acquisition proves a PAC alternative cannot duplicate a request.
    fileprivate let acquired: NIOLockedValueBox<Bool>?

    var failedBeforeExchange: Bool { acquired?.withLockedValue { !$0 } ?? false }
}

/// An upstream connection and the pool's bookkeeping for it.
///
/// Its mutable fields are read and written from the pool's callers, the
/// channel's loop and `CONNECTHandler`, so they live together behind one
/// lock: a reader sees one consistent `Metadata`, never a field from before
/// and another from after a change. That lock is a leaf: it is taken alone
/// or with the pool lock already held (pool, then connection, never the
/// reverse), and nothing runs under it but the field access. What the pool
/// decides from these fields (whether an idle connection may be handed out
/// or retired) is decided under the pool lock, which every `inUse` change
/// the pool makes also holds.
package final class PooledUpstreamConnection: @unchecked Sendable {
    fileprivate struct Metadata {
        var authenticated = false
        /// Bumped by each `ConnectionPool.resetAuthentication`, so an
        /// exchange that began before a reset cannot mark the connection
        /// authenticated again when it ends.
        var authGeneration: UInt64 = 0
        var authMethod: String?
        var inUse = false
        var lastUsedAt = Date()
        var isDedicatedTunnel = false
        var hasIdled = false
        var retiredByPool = false
    }

    package let id = UUID()
    package let proxy: UpstreamProxy
    package let channel: Channel
    package let createdAt = Date()
    private let metadata = NIOLockedValueBox(Metadata())
    package fileprivate(set) var authenticated: Bool {
        get { metadata.withLockedValue { $0.authenticated } }
        set { metadata.withLockedValue { $0.authenticated = newValue } }
    }
    package var authMethod: String? { metadata.withLockedValue { $0.authMethod } }
    package fileprivate(set) var inUse: Bool {
        get { metadata.withLockedValue { $0.inUse } }
        set { metadata.withLockedValue { $0.inUse = newValue } }
    }
    package var lastUsedAt: Date {
        get { metadata.withLockedValue { $0.lastUsedAt } }
        set { metadata.withLockedValue { $0.lastUsedAt = newValue } }
    }
    /// Whether it sat idle in the pool before this use; an idle socket can die without a word.
    package var hasIdled: Bool { metadata.withLockedValue { $0.hasIdled } }
    /// Set by the pool before it publishes a dedicated tunnel, never after.
    /// Package-settable so tests can build synthetic states for the pure
    /// filters.
    package var isDedicatedTunnel: Bool {
        get { metadata.withLockedValue { $0.isDedicatedTunnel } }
        set { metadata.withLockedValue { $0.isDedicatedTunnel = newValue } }
    }
    /// The runtime transition registry's record of it, set before the pool
    /// publishes it (#156), and never again. Retired once a
    /// confirmed-VPN-transition sweep closed it: whatever its exchange then
    /// fails with is the sweep's doing, not the upstream's.
    package fileprivate(set) var transitionTicket: TransitionTicket?

    /// Whether a VPN-transition sweep closed it.
    package var wasRetiredByVPNTransition: Bool { transitionTicket?.isRetired ?? false }

    /// A shutdown or restart need not retire the VPN ticket (#432).
    fileprivate var retirement: ConnectionPoolError? {
        if wasRetiredByVPNTransition { return .vpnTransitionDuringConnect }
        return metadata.withLockedValue { $0.retiredByPool } ? .exchangeRetired(responseStarted: false) : nil
    }

    package init(proxy: UpstreamProxy, channel: Channel) {
        self.proxy = proxy
        self.channel = channel
    }

    package func markAuthenticated(authMethod: String?) {
        metadata.withLockedValue { state in
            state.authenticated = authMethod != NoSignInAuthenticator.method
            if let authMethod {
                state.authMethod = authMethod
            }
        }
    }

    /// One consistent copy of the fields, for a decision that reads several.
    fileprivate var snapshot: Metadata { metadata.withLockedValue { $0 } }

    fileprivate func update<T>(_ body: (inout Metadata) -> T) -> T {
        metadata.withLockedValue(body)
    }

    /// Whether it is authenticated, and the reset generation that answer
    /// belongs to; hand the generation back to `markAuthenticated(since:)`.
    fileprivate func authenticationState() -> (authenticated: Bool, generation: UInt64) {
        metadata.withLockedValue { ($0.authenticated, $0.authGeneration) }
    }

    /// An exchange that began at `generation` succeeded. It marks the
    /// connection authenticated only if no reset came in between; the auth
    /// method it used is recorded either way, since that is what it used.
    fileprivate func markAuthenticated(since generation: UInt64, authMethod: String?) {
        metadata.withLockedValue { state in
            if state.authGeneration == generation, authMethod != NoSignInAuthenticator.method {
                state.authenticated = true
            }
            if let authMethod {
                state.authMethod = authMethod
            }
        }
    }

    fileprivate func resetAuthentication() {
        metadata.withLockedValue { state in
            state.authenticated = false
            state.authGeneration &+= 1
        }
    }

    /// Test-only factory that constructs a connection in an arbitrary state.
    ///
    /// Production code MUST NOT use this — `inUse` and `authenticated` are
    /// `fileprivate(set)` because they're invariants of the pool's
    /// acquire/release/auth lifecycle. This factory exists so unit tests can
    /// exercise filter/policy code (e.g. `connectionIDsToClose(from:scope:)`)
    /// against synthetic states without standing up a live pool.
    package static func makeForTesting(
        proxy: UpstreamProxy,
        channel: Channel,
        inUse: Bool = false,
        isDedicatedTunnel: Bool = false,
        authenticated: Bool = false
    ) -> PooledUpstreamConnection {
        let conn = PooledUpstreamConnection(proxy: proxy, channel: channel)
        conn.inUse = inUse
        conn.isDedicatedTunnel = isDedicatedTunnel
        conn.authenticated = authenticated
        return conn
    }
}

private extension Array where Element == PooledUpstreamConnection {
    /// Takes the most recently released connection on `loop`, and the most recently released of all when none
    /// is on it. One upstream's idle connections are pool members, so the scan is over at most `maxConnections`.
    mutating func popLast(preferring loop: EventLoop?) -> PooledUpstreamConnection? {
        guard let loop, let index = lastIndex(where: { $0.channel.eventLoop === loop }) else { return popLast() }
        return remove(at: index)
    }
}

package final class ConnectionPool: @unchecked Sendable {
    private static let maxConnectionAgeSeconds: TimeInterval = 300
    /// The data-path connect budget never drops below this, whatever the
    /// config says: a shorter dial gives up on a slow but healthy upstream.
    package static let defaultMinimumConnectTimeout: TimeInterval = 0.5

    private let group: EventLoopGroup
    private let logger: any LogSink
    private let configProvider: () -> ProxyConfig
    private let authenticatorProvider: (UpstreamProxy) throws -> ProxyAuthenticator
    private let authHandshakeLimiter: AuthHandshakeLimiter
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let minimumConnectTimeout: TimeInterval
    private let lock = NIOLock()
    private var idleConnections: [UUID: [PooledUpstreamConnection]] = [:]
    private var allConnections: [UUID: PooledUpstreamConnection] = [:]
    private var connectionIDsByChannel: [ObjectIdentifier: UUID] = [:]
    private var breakers: [UUID: UpstreamCircuitBreaker] = [:]
    private var silences: [UUID: UpstreamSilences] = [:]
    /// Cached `(name, endpoint)` for each upstream we've seen, used so the
    /// transition-event emission can carry human-readable upstream identity
    /// without re-querying `configProvider().enabledUpstreams` on every fire
    /// (the config could have changed by the time we emit, and we want the
    /// event tagged with the upstream that actually transitioned).
    private var upstreamIdentities: [UUID: (name: String, endpoint: String)] = [:]
    private var pendingConnectionCount = 0
    /// Tracks every connection this pool dials for VPN migration; shared by
    /// the whole runtime, so it outlives this pool (#156).
    private let sockets: OutboundSocketRegistry
    private let proxyAddresses: ProxyAddressLookup?
    private var preferredProxyIndex = 0
    private var selectionCounter = 0
    private var lastSelectedUpstreamID: UUID?
    /// Advanced by every `resetCircuitsAfterFlap`. An attempt keeps the value it started under, and a failure it
    /// reports after a later reset is not counted.
    private var breakerResetEpoch: UInt64 = 0
    /// A dead upstream fails every request the same way, so a repeated move is counted rather than reported.
    private let failoverGate = RuntimeEventRepeatGate()

    package init(
        group: EventLoopGroup,
        logger: any LogSink,
        configProvider: @escaping () -> ProxyConfig,
        authenticatorProvider: @escaping (UpstreamProxy) throws -> ProxyAuthenticator,
        authHandshakeLimiter: AuthHandshakeLimiter = AuthHandshakeLimiter(),
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        sockets: OutboundSocketRegistry = .standalone(),
        proxyAddresses: ProxyAddressLookup? = nil,
        // Exposed only so failover tests can dial dead upstreams without
        // waiting out the production floor once per upstream.
        minimumConnectTimeout: TimeInterval = ConnectionPool.defaultMinimumConnectTimeout
    ) {
        self.minimumConnectTimeout = minimumConnectTimeout
        self.group = group
        self.logger = logger
        self.configProvider = configProvider
        self.authenticatorProvider = authenticatorProvider
        self.authHandshakeLimiter = authHandshakeLimiter
        self.eventSink = eventSink
        self.sockets = sockets
        self.proxyAddresses = proxyAddresses
    }

    package func exchange(head: HTTPRequestHead, body: ByteBuffer?) -> EventLoopFuture<UpstreamExchangeResponse> {
        exchange(head: head, requestBody: body.map(HTTPRequestBody.memory))
    }

    package func exchange(head: HTTPRequestHead, requestBody: HTTPRequestBody?) -> EventLoopFuture<UpstreamExchangeResponse> {
        var route = UpstreamRoute()
        guard let attempt = attempt(on: &route, origin: ExchangeOrigin(head), { attempt in
            bufferedExchange(on: attempt, head: head, requestBody: requestBody, allowRetry: true,
                             preferFreshConnection: false, authSource: nil)
        }) else {
            return group.next().makeFailedFuture(ConnectionPoolError.noUpstreamsConfigured)
        }
        return attempt.result
    }

    package func streamingExchange(
        head: HTTPRequestHead,
        body: ByteBuffer?,
        clientChannel: Channel,
        authSource: String? = nil,
        forcedProxy: UpstreamProxy? = nil
    ) -> EventLoopFuture<StreamingExchangeResult> {
        streamingExchange(
            head: head,
            requestBody: body.map(HTTPRequestBody.memory),
            clientChannel: clientChannel,
            authSource: authSource,
            forcedProxy: forcedProxy
        )
    }

    package func streamingExchange(
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        clientChannel: Channel,
        authSource: String? = nil,
        forcedProxy: UpstreamProxy? = nil
    ) -> EventLoopFuture<StreamingExchangeResult> {
        startStreamingExchange(
            head: head,
            requestBody: requestBody,
            clientChannel: clientChannel,
            authSource: authSource,
            forcedProxy: forcedProxy
        ).result
    }

    /// Starts an exchange and says which upstream it dials. A caller that
    /// reports the failure names `upstream`: `activeUpstream()` is the
    /// pool-wide last selection, which a concurrent request can move.
    package func startStreamingExchange(
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        clientChannel: Channel,
        authSource: String? = nil,
        forcedProxy: UpstreamProxy? = nil,
        exchange: ProxyExchange? = nil
    ) -> StreamingExchangeAttempt {
        let acquired = forcedProxy.map { _ in NIOLockedValueBox(false) }
        var route = UpstreamRoute(only: forcedProxy)
        guard let attempt = attempt(on: &route, origin: ExchangeOrigin(head), { attempt in
            streamingExchange(
                head: head, requestBody: requestBody, clientChannel: clientChannel, authSource: authSource,
                attempt: attempt, acquired: acquired, exchange: exchange
            )
        }) else {
            return StreamingExchangeAttempt(
                upstream: nil, result: group.next().makeFailedFuture(ConnectionPoolError.noUpstreamsConfigured), acquired: nil
            )
        }
        return StreamingExchangeAttempt(upstream: attempt.upstream, result: attempt.result, acquired: acquired)
    }

    private func streamingExchange(
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        clientChannel: Channel,
        authSource: String?,
        attempt: UpstreamAttempt,
        acquired: NIOLockedValueBox<Bool>?,
        exchange: ProxyExchange?
    ) -> EventLoopFuture<StreamingExchangeResult> {
        let proxy = attempt.proxy
        exchange?.select(proxy.endpoint)
        let start = Date()
        let result = acquireHTTPConnection(
            for: proxy,
            target: head.uri,
            preferFreshConnection: false,
            preferredLoop: clientChannel.eventLoop
        ).flatMap { [weak self] connection -> EventLoopFuture<StreamingExchangeResult> in
            guard let self else {
                return connection.channel.eventLoop.makeFailedFuture(ConnectionPoolError.invalidResponse)
            }
            acquired?.withLockedValue { $0 = true }
            return self.attributingRetirement(self.performStreamingExchange(
                head: head,
                requestBody: requestBody,
                clientChannel: clientChannel,
                connection: connection,
                proxy: proxy,
                authSource: authSource,
                exchange: exchange,
                onResponseHead: { [weak self] in self?.recordProbeAnswered(by: attempt) }
            ), connection: connection).flatMap { result in
                self.recordAnswer(from: result.upstream, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
                return connection.channel.eventLoop.makeSucceededFuture(result)
            }
        }
        // Mirror the buffered path: acquire-time failures (e.g. immediate
        // connect-refused on a dead upstream) are upstream health signals and
        // must feed the breaker. Local capacity signals are not upstream
        // failures and are excluded below.
        // A client that hung up after the upstream answered in full is a
        // success for the upstream, not a breaker signal.
        return result.flatMapError { [weak self] (error: Error) -> EventLoopFuture<StreamingExchangeResult> in
            guard let self else { return result }
            if ConnectionPoolError.isClientClosedDuringResponse(error) {
                self.recordAnswer(from: proxy, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
            } else {
                self.recordExchangeError(error, for: attempt, origin: ExchangeOrigin(head))
            }
            return self.group.next().makeFailedFuture(error)
        }
    }

    /// Dials a dedicated tunnel connection to the next upstream on `route` and runs `handshake` on it. `nil` when none is left.
    /// The dial and the handshake are one exchange for the breaker: a tunnel `handshake` established is a success,
    /// and a failed dial or handshake is recorded as any exchange's failure. A half-open probe the selection took
    /// is held until `handshake`'s future completes. `clientLoop` is the loop of the client channel the tunnel
    /// will be relayed to, and the tunnel is dialed on it; `nil` when no client channel exists.
    package func makeDedicatedTunnelConnection<Tunnel: Sendable>(
        on route: inout UpstreamRoute, target: String, clientLoop: EventLoop? = nil,
        exchange: ProxyExchange? = nil,
        handshake: @escaping @Sendable (PooledUpstreamConnection) -> EventLoopFuture<Tunnel>
    ) -> EventLoopFuture<Tunnel>? {
        let origin = ExchangeOrigin.connect(target)
        return attempt(on: &route, origin: origin) { attempt in
            exchange?.select(attempt.proxy.endpoint)
            let start = Date()
            return acquireConnection(for: attempt.proxy, target: target, mode: .dedicatedTunnel) {
                connectToUpstreamProxy(attempt.proxy, on: clientLoop)
            }.flatMap(handshake)
                .map { [weak self] (tunnel: Tunnel) -> Tunnel in
                    self?.recordAnswer(from: attempt.proxy, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
                    return tunnel
                }
                .flatMapErrorThrowing { [weak self] error in
                    self?.recordExchangeError(error, for: attempt, origin: origin)
                    throw error
                }
        }?.result
    }

    /// Runs `body` on the next upstream of `route` and records it there; `nil` when the route has none left. A half-open
    /// probe the selection took is ended before `result` completes, whatever the outcome (#279).
    private func attempt<Value: Sendable>(
        on route: inout UpstreamRoute, origin: ExchangeOrigin, _ body: (UpstreamAttempt) -> EventLoopFuture<Value>
    ) -> (upstream: UpstreamProxy, result: EventLoopFuture<Value>)? {
        let selected = route.isFixed
            ? route.nextInChain.map { UpstreamAttempt(proxy: $0, probe: nil, resetEpoch: lock.withLock { breakerResetEpoch }) }
            : selectProxy(from: configProvider(), for: route)
        guard let attempt = selected else { return nil }
        reportFailover(to: attempt.proxy, on: route, origin: origin)
        route.ask(attempt.proxy)
        let result = body(attempt)
        guard let probe = attempt.probe else { return (attempt.proxy, result) }
        let ended = result.eventLoop.makePromise(of: Value.self)
        result.whenComplete { [weak self] outcome in
            self?.endProbe(probe, of: attempt.proxy, origin: origin, outcome: outcome.map { _ in () })
            ended.completeWith(outcome)
        }
        return (attempt.proxy, ended.futureResult)
    }

    /// Made from the selection about to be dialed, so it cannot name another upstream (#310).
    private func reportFailover(to next: UpstreamProxy, on route: UpstreamRoute, origin: ExchangeOrigin) {
        guard let previous = route.asked.last, let failure = route.failure else { return }
        let reason = Self.failoverReason(failure)
        guard let suppressed = failoverGate.admit(host: "\(previous.endpoint) \(next.endpoint)", reason: reason) else { return }
        let event = RuntimeEvent(
            kind: .routing, event: "upstream.failover",
            detail: "target=\(SensitiveValueSanitizer.observableTarget(origin.description)) from=\(previous.endpoint) to=\(next.endpoint) "
                + "reason=\(reason) attempt=\(route.asked.count + 1) suppressed=\(suppressed)"
        )
        eventSink?(event)
        logger.log(.warning, "\(event.event) \(event.detail ?? ""): \(failure.displayDescription)", category: .proxy)
    }

    private static func failoverReason(_ error: Error) -> String {
        if ConnectionPoolError.isUpstreamResponseTimedOut(error) { return "silence" }
        if case .upstreamReturnedStatus(let code, _)? = error as? ConnectionPoolError { return "status_\(code)" }
        return ConnectFailureKind(error).rawValue
    }

    private func endProbe(
        _ probe: UpstreamCircuitBreaker.HalfOpenProbe, of proxy: UpstreamProxy, origin: ExchangeOrigin, outcome: Result<Void, Error>
    ) {
        let released = lock.withLock { breakers[proxy.id]?.endProbe(probe) ?? false }
        guard released else { return }
        let ending = Self.probeEnding(outcome)
        eventSink?(RuntimeEvent(
            kind: .health, event: "upstream.probe_released",
            detail: "upstream=\(proxy.name) endpoint=\(proxy.endpoint) origin=\(origin) ending=\(ending)"
        ))
        logger.log(.info, "Upstream \(proxy.name)'s half-open probe to \(origin) ended without a verdict (\(ending)); the next request probes it again.", category: .network)
    }

    private static func probeEnding(_ outcome: Result<Void, Error>) -> String {
        guard case .failure(let error) = outcome else { return "unrecorded" }
        if ConnectionPoolError.isUpstreamResponseTimedOut(error) { return "silence" }
        if ConnectionPoolError.isLocalNonUpstreamFailure(error) { return "local" }
        return "unrecorded"
    }

    private func authHandshakeLimits() -> AuthHandshakeLimiter.Limits {
        let config = configProvider()
        return AuthHandshakeLimiter.Limits(
            total: config.pendingAuthHandshakeGlobalLimit,
            perSource: config.pendingAuthHandshakesPerSource
        )
    }

    package func removeDedicatedTunnel(_ connection: PooledUpstreamConnection) {
        lock.withLockVoid {
            removeConnectionLocked(id: connection.id)
        }
    }

    /// The dial landed after its owner left. Retire the unused socket without blaming the upstream.
    func abandonDedicatedTunnel(_ connection: PooledUpstreamConnection, target: String, clientClosed: Bool) -> ConnectionPoolError {
        connection.channel.close(mode: .all, promise: nil)
        removeDedicatedTunnel(connection)
        let error: ConnectionPoolError = clientClosed ? .tunnelClientClosed : .tunnelCoordinatorReleased
        let event = RuntimeEvent(
            kind: .connection, event: "connection.tunnel_abandoned",
            detail: "target=\(SensitiveValueSanitizer.observableTarget(target)) upstream=\(connection.proxy.endpoint)" + (clientClosed ? " reason=client_closed" : "")
        )
        eventSink?(event)
        logger.log(.info, "\(event.event) \(event.detail ?? ""): \(error.displayDescription) Closed the unused connection.", category: .proxy)
        return error
    }

    package func removeDedicatedTunnelByChannel(_ channel: Channel) {
        lock.withLockVoid {
            let channelID = ObjectIdentifier(channel)
            if let key = connectionIDsByChannel[channelID],
               allConnections[key]?.isDedicatedTunnel == true {
                removeConnectionLocked(id: key)
            }
        }
    }

    package func healthCheck(urlString: String) async -> HealthCheckResult {
        // The explicit check runs whether or not the proxy was started, so it cannot rely on
        // the start's validation. A persisted duration past the runtime's range is refused
        // here, with its field, before any conversion or connect.
        if let field = Self.firstUnrepresentableExchangeDuration(in: configProvider()) {
            let refusal = RuntimeDurationRefusal(scope: .healthCheck, field: field)
            eventSink?(refusal.event)
            logger.log(.error, refusal.event.detail ?? refusal.event.event, category: .network)
            return .unhealthy(.configurationRefused(detail: refusal.errorDescription ?? ""), responseTimeMS: 0)
        }
        let start = Date()
        let head = HTTPRequestHead(
            version: .http1_1, method: .HEAD, uri: urlString, headers: ["Host": URL(string: urlString)?.host ?? "example.com"]
        )
        // The probe timeout bounds a connect made for this check; a pooled
        // connection is reused as is.
        // Canonical seconds, not the whole-millisecond legacy reading: a 1.001-second
        // probe keeps its millisecond, and the floor is still one millisecond.
        let probeTimeout = TimeAmount.nanoseconds(max(DurationUnits.runtimeNanoseconds(configProvider().health.connectionCheckTimeout), 1_000_000))
        do {
            var route = UpstreamRoute()
            guard let attempt = attempt(on: &route, origin: ExchangeOrigin(head), { attempt in
                let proxy = attempt.proxy
                return bufferedExchange(
                    on: attempt, head: head, requestBody: nil, allowRetry: true,
                    preferFreshConnection: false, authSource: nil, connectTimeout: probeTimeout, isHealthCheck: true
                ).flatMapError { error in
                    guard ConnectionPoolError.isIdleConnectionSilent(error) else { return self.group.next().makeFailedFuture(error) }
                    let event = RuntimeEvent(
                        kind: .health, event: "health.idle_connection_silent",
                        detail: "upstream=\(proxy.name) endpoint=\(proxy.endpoint) retry=fresh_connection"
                    )
                    self.eventSink?(event)
                    self.logger.log(.info, "Health check got no answer from \(proxy.endpoint) on an idle connection; asking a fresh one.", category: .network)
                    return self.bufferedExchange(
                        on: attempt, head: head, requestBody: nil, allowRetry: false,
                        preferFreshConnection: true, authSource: nil, connectTimeout: probeTimeout, isHealthCheck: true
                    )
                }
            }) else { throw ConnectionPoolError.noUpstreamsConfigured }
            let response = try await attempt.result.get()
            let elapsed = Int(Date().timeIntervalSince(start) * 1_000)
            let code = Int(response.head.status.code)
            let upstream = response.upstream.endpoint
            // A 407 reaches here only under `AuthenticationMode.none`, which passes it on: the upstream wants a sign-in Conduit will not send.
            if (200..<500).contains(code), code != 407 {
                return .healthy(summary: "Healthy via \(upstream)", activeUpstream: upstream, responseTimeMS: elapsed)
            }
            return .unhealthy(.upstreamStatus(code: code, upstream: upstream), activeUpstream: upstream, responseTimeMS: elapsed)
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1_000)
            let detail = error.displayDescription
            return .unhealthy(Self.healthFailure(for: error, detail: detail), responseTimeMS: elapsed)
        }
    }

    /// The durations an exchange converts: the probe budget, the response wait, and the
    /// connect budget. Every entry that can run an exchange (the explicit health check,
    /// tunnel start, `pm-tunnel`) asks `firstUnrepresentableExchangeDuration` before it
    /// converts anything, and refuses by field. Proxy start is validated already.
    package static let exchangeDurations: [RuntimeDurationField] = [
        .connectionCheckTimeout, .upstreamResponseTimeout, .upstreamConnectTimeout,
    ]

    /// The first exchange duration the runtime cannot hold, or nil. Only the field is
    /// returned, never the value.
    package static func firstUnrepresentableExchangeDuration(in config: ProxyConfig) -> RuntimeDurationField? {
        config.firstUnrepresentableDuration(among: exchangeDurations)
    }

    /// Recovery branches on this: only `.unreachable` skips re-authentication,
    /// so an upstream that answered with a final 407 must not land there.
    static func healthFailure(for error: Error, detail: String) -> HealthCheckFailure {
        if ConnectionPoolError.isAuthHandshakeLimitExceeded(error) { return .localLimit(detail: detail) }
        if error.isCredentialUnavailable { return .credentialUnavailable(detail: detail) }
        if case ConnectionPoolError.authenticationRejected? = error as? ConnectionPoolError {
            return .authenticationRejected(detail: detail)
        }
        return .unreachable(detail: detail)
    }

    package func upstreamStatuses() -> [UpstreamRuntimeStatus] {
        let proxies = configProvider().enabledUpstreams
        return lock.withLock {
            syncUpstreamStatesLocked(with: proxies)
            return proxies.map { proxy in
                let breaker = breakers[proxy.id] ?? UpstreamCircuitBreaker()
                return UpstreamRuntimeStatus(
                    id: proxy.id,
                    name: proxy.name,
                    endpoint: proxy.endpoint,
                    circuitState: breaker.state,
                    ewmaLatencyMS: breaker.ewmaLatencyMS,
                    consecutiveFailures: breaker.consecutiveFailures,
                    openUntil: breaker.state == .open ? breaker.openUntil : nil
                )
            }
        }
    }

    /// Dials every enabled upstream `perUpstream` times and leaves the connections idle in the pool. Every dial has
    /// started when this returns, under the breaker reset epoch of that moment; the future completes once each has
    /// landed or failed, and never fails.
    package func prewarmConnections(perUpstream: Int = 1) -> EventLoopFuture<Void> {
        let (proxies, resetEpoch) = lock.withLock {
            let current = configProvider().enabledUpstreams
            syncUpstreamStatesLocked(with: current)
            return (current, breakerResetEpoch)
        }
        // Spread over the group's loops, one after another, so that a client more often finds an idle connection
        // on its own loop.
        let loops = Array(group.makeIterator())
        var dialed = 0
        let dials = proxies.flatMap { proxy in
            (0..<max(0, perUpstream)).map { _ in
                let loop = loops.isEmpty ? nil : loops[dialed % loops.count]
                dialed += 1
                let attempt = UpstreamAttempt(proxy: proxy, probe: nil, resetEpoch: resetEpoch)
                // Through acquisition, so a prewarm dial holds a pool slot and is tracked for VPN migration. Not a
                // selection: every upstream is prewarmed at once, and the last dial to land would otherwise become
                // the active upstream (#164).
                return acquireHTTPConnection(for: proxy, target: "prewarm", preferFreshConnection: true, selects: false, preferredLoop: loop)
                    .map { [weak self] connection in
                        self?.release(connection, keepAlive: true)
                        self?.logger.log(.debug, "Prewarmed upstream connection for \(proxy.endpoint).", category: .proxy)
                    }
                    .recover { [weak self] error in
                        if !ConnectionPoolError.isLocalNonUpstreamFailure(error) {
                            self?.recordFailure(of: attempt, answered: false, origin: "prewarm")
                        }
                        self?.logger.log(.debug, "Prewarm failed for \(proxy.endpoint): \(error.displayDescription)", category: .proxy)
                    }
            }
        }
        return EventLoopFuture.andAllSucceed(dials, on: group.next())
    }

    /// Pure filter: returns the IDs of connections that should be reaped as stalled.
    /// Dedicated tunnel connections are always exempt.
    package static func stalledConnectionIDs(
        from connections: some Collection<PooledUpstreamConnection>,
        olderThan timeout: TimeInterval
    ) -> Set<UUID> {
        let cutoff = Date().addingTimeInterval(-timeout)
        return Set(connections.filter {
            let state = $0.snapshot
            return !state.inUse && !state.isDedicatedTunnel && state.lastUsedAt < cutoff
        }.map(\.id))
    }

    /// Chooses and removes the stalled connections in one hold of the pool
    /// lock, so an acquisition can never hand one out after it was chosen;
    /// the channels close, and the log lines go out, after the lock is
    /// released.
    @discardableResult
    package func closeStalledConnections(olderThan timeout: TimeInterval) -> Int {
        let stale = lock.withLock {
            retireConnectionsLocked(ids: Self.stalledConnectionIDs(from: allConnections.values, olderThan: timeout))
        }
        for connection in stale {
            connection.channel.close(mode: .all, promise: nil)
            logger.log(.warning, "Closed stalled upstream connection to \(connection.proxy.endpoint).", category: .proxy)
        }
        return stale.count
    }

    // MARK: - Pool management

    /// Every connection in the pool authenticates again on its next
    /// exchange, including one whose exchange is in flight now: when that
    /// exchange ends it does not mark the connection authenticated again.
    package func resetAuthentication() {
        lock.withLockVoid {
            for connection in allConnections.values {
                connection.resetAuthentication()
            }
        }
    }

    /// Under `AuthenticationMode.none` a socket that signed in under another mode is not reused: an upstream that binds the sign-in to
    /// the connection, as NTLM does, would serve it as the old identity.
    static func holdsAnotherSignIn(_ connection: PooledUpstreamConnection, under mode: AuthenticationMode) -> Bool {
        guard mode == .none, let method = connection.snapshot.authMethod else { return false }
        return method != NoSignInAuthenticator.method
    }

    package func switchToNextUpstream() -> String? {
        let proxies = configProvider().enabledUpstreams
        guard !proxies.isEmpty else { return nil }
        let nextIndex = lock.withLock { () -> Int in
            syncUpstreamStatesLocked(with: proxies)
            preferredProxyIndex = (preferredProxyIndex + 1) % proxies.count
            lastSelectedUpstreamID = proxies[preferredProxyIndex].id
            return preferredProxyIndex
        }
        return proxies[nextIndex].endpoint
    }

    package func activeUpstream() -> String? {
        let proxies = configProvider().enabledUpstreams
        guard !proxies.isEmpty else { return nil }
        return lock.withLock {
            syncUpstreamStatesLocked(with: proxies)
            if let lastSelectedUpstreamID,
               let proxy = proxies.first(where: { $0.id == lastSelectedUpstreamID }) {
                return proxy.endpoint
            }
            let index = min(preferredProxyIndex, max(0, proxies.count - 1))
            return proxies[index].endpoint
        }
    }

    package var eventLoop: EventLoop {
        group.next()
    }

    package var upstreamResponseTimeout: TimeAmount {
        let seconds = max(configProvider().upstreamResponseTimeoutSeconds, 0.1)
        return .nanoseconds(DurationUnits.runtimeNanoseconds(seconds))
    }

    package var allConnectionSnapshot: [PooledUpstreamConnection] {
        lock.withLock { Array(allConnections.values) }
    }

    /// Close pooled upstream connections according to `scope`.
    ///
    /// Default `scope: .all` preserves the historical behavior so existing call sites
    /// that genuinely want a full nuke (process shutdown, CLI cleanup) compile unchanged.
    ///
    /// New control-plane callers (listener recycle, proxy-config restart) should pass
    /// `.allButDedicated` or `.idleOnly` to avoid tearing down active client-owned tunnels.
    /// See `docs/design-vpn-flap-resilience.md` for the policy.
    ///
    /// The connections are chosen and removed in one hold of the pool lock,
    /// so a concurrent acquisition either took an idle connection first (it
    /// is then in use, and `.idleOnly` keeps it) or can no longer find it.
    /// The channels close after the lock is released.
    @discardableResult
    package func closeAll(scope: CloseScope = .all) -> Int {
        let closing = lock.withLock {
            retireConnectionsLocked(ids: Self.connectionIDsToClose(from: allConnections.values, scope: scope))
        }
        for connection in closing {
            // Closing can immediately run the response decoder's EOF path.
            connection.update { $0.retiredByPool = true }
            connection.channel.close(mode: .all, promise: nil)
        }
        return closing.count
    }

    /// The runtime's outbound socket registry, for a caller dialing DIRECT
    /// beside this pool.
    package var socketRegistry: OutboundSocketRegistry { sockets }

    /// Pure filter exposed for unit testing: returns the IDs of connections that
    /// should be closed for a given `scope`. Mirrors the `stalledConnectionIDs`
    /// pattern so the policy can be tested without standing up a live pool.
    package static func connectionIDsToClose(
        from connections: some Collection<PooledUpstreamConnection>,
        scope: CloseScope
    ) -> Set<UUID> {
        switch scope {
        case .all:
            return Set(connections.map(\.id))
        case .allButDedicated:
            return Set(connections.lazy.filter { !$0.isDedicatedTunnel }.map(\.id))
        case .idleOnly:
            return Set(connections.lazy.filter {
                let state = $0.snapshot
                return !state.inUse && !state.isDedicatedTunnel
            }.map(\.id))
        }
    }

    private enum AcquireResult {
        case idle(PooledUpstreamConnection)
        case needsNew
        case exhausted
    }

    /// `connectTimeout` overrides the data-path budget for a new connection;
    /// the health check passes the probe timeout. An idle pooled connection
    /// is reused without connecting.
    /// `selects`: whether the connection makes `proxy` the active upstream.
    /// `preferredLoop`: the loop of the client channel the exchange writes to, when it has one. An idle connection
    /// on that loop is taken first, then any idle connection, and only then is one dialed, on that loop. Reusing a
    /// connection on another loop costs hops; dialing instead would cost the upstream an authentication handshake.
    private func acquireHTTPConnection(
        for proxy: UpstreamProxy,
        target: String,
        preferFreshConnection: Bool,
        connectTimeout: TimeAmount? = nil,
        selects: Bool = true,
        preferredLoop: EventLoop? = nil
    ) -> EventLoopFuture<PooledUpstreamConnection> {
        acquireConnection(for: proxy, target: target, mode: preferFreshConnection ? .freshHTTP : .http,
                          selects: selects, preferredLoop: preferredLoop) {
            connectToUpstreamProxy(proxy, on: preferredLoop, connectTimeout: connectTimeout) { channel in
                do {
                    try channel.pipeline.syncOperations.addHandler(HTTPRequestEncoder(), name: ProxyPipelineNames.upstreamEncoder)
                    try channel.pipeline.syncOperations.addHandler(ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes), maximumBufferSize: nil), name: ProxyPipelineNames.upstreamDecoder)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
        }
    }

    enum AcquisitionMode {
        case http, freshHTTP, dedicatedTunnel
    }

    /// Reuse, reserve or refuse under the same lock. Only admission can grow
    /// the total. A lower live limit stops new dials without revoking slots
    /// already held by connections or in-flight dials (#429).
    func acquireConnection(
        for proxy: UpstreamProxy, target: String, mode: AcquisitionMode,
        selects: Bool = true, preferredLoop: EventLoop? = nil,
        dial: () -> EventLoopFuture<Channel>
    ) -> EventLoopFuture<PooledUpstreamConnection> {
        var retired: [PooledUpstreamConnection] = []
        let result: AcquireResult = lock.withLock {
            let config = configProvider()
            syncUpstreamStatesLocked(with: config.enabledUpstreams)
            retired = pruneExpiredIdleConnectionsLocked(now: .now)
            if mode == .http {
                while let existing = idleConnections[proxy.id]?.popLast(preferring: preferredLoop) {
                    guard allConnections[existing.id] != nil else { continue }
                    if isConnectionExpired(existing, now: .now) || !existing.channel.isActive || existing.wasRetiredByVPNTransition
                        || !namesCurrentEndpointLocked(existing.proxy) || Self.holdsAnotherSignIn(existing, under: config.authMode) {
                        retired.append(contentsOf: retireConnectionsLocked(ids: [existing.id]))
                        continue
                    }
                    existing.update { state in
                        state.inUse = true
                        state.lastUsedAt = .now
                    }
                    if selects { lastSelectedUpstreamID = proxy.id }
                    return .idle(existing)
                }
            }
            if allConnections.count + pendingConnectionCount >= config.maxConnections {
                return .exhausted
            }
            pendingConnectionCount += 1
            if selects { lastSelectedUpstreamID = proxy.id }
            preconditionCapacityLocked(maxConnections: config.maxConnections)
            return .needsNew
        }
        for connection in retired {
            connection.channel.close(mode: .all, promise: nil)
        }

        switch result {
        case .idle(let conn):
            return conn.channel.eventLoop.makeSucceededFuture(conn)
        case .exhausted:
            return group.next().makeFailedFuture(ConnectionPoolError.poolExhausted)
        case .needsNew:
            return dial().flatMapThrowing { [weak self] channel in
                // A restart can release the pool while the dial is in flight.
                // No one else would track or close the orphaned socket (#159).
                guard let self else {
                    channel.close(mode: .all, promise: nil)
                    throw ChannelError.ioOnClosedChannel
                }
                let connection = PooledUpstreamConnection(proxy: proxy, channel: channel)
                connection.isDedicatedTunnel = mode == .dedicatedTunnel
                try self.insertDialedConnection(connection, target: target, selects: selects)
                let suffix = mode == .dedicatedTunnel ? " (raw)" : ""
                self.logger.log(.info, "Connected to upstream proxy \(proxy.endpoint)\(suffix).", category: .proxy)
                return connection
            }.flatMapErrorThrowing { [weak self] error in
                if let self { self.lock.withLockVoid { self.releaseReservationLocked() } }
                throw error
            }
        }
    }

    private func release(_ connection: PooledUpstreamConnection, keepAlive: Bool) {
        guard keepAlive, connection.channel.isActive, !isConnectionExpired(connection, now: .now) else {
            connection.channel.close(mode: .all, promise: nil)
            lock.withLockVoid {
                connection.update { state in
                    state.lastUsedAt = .now
                    state.inUse = false
                }
                self.removeConnectionLocked(id: connection.id)
            }
            return
        }

        let pooled: Bool = lock.withLock {
            connection.update { state in
                state.lastUsedAt = .now
                state.inUse = false
                state.hasIdled = true
            }
            // A connection retired while it was in use (`closeAll`, a close
            // that already landed) stays out: idle means a pool member.
            guard self.allConnections[connection.id] != nil else { return false }
            self.idleConnections[connection.proxy.id, default: []].append(connection)
            return true
        }
        if !pooled {
            // Whatever retired it closes it; this only makes sure nothing
            // outside the pool is left open.
            connection.channel.close(mode: .all, promise: nil)
        }
    }

    /// An exchange on a connection a VPN-transition sweep closed failed
    /// because of the sweep: report it as a local failure, like a pool
    /// shutdown, so it is neither retried nor fed to the breaker (#148).
    /// A started stream still forbids a second status and a client hang-up
    /// after a complete answer remains its own case (#432).
    private func attributingRetirement<T>(_ exchange: EventLoopFuture<T>, connection: PooledUpstreamConnection) -> EventLoopFuture<T> {
        exchange.flatMapErrorThrowing { error in
            guard !ConnectionPoolError.isClientClosedDuringResponse(error),
                  let reason = connection.retirement else { throw error }
            if ConnectionPoolError.isStreamingResponseInterrupted(error) {
                throw ConnectionPoolError.exchangeRetired(responseStarted: true)
            }
            throw reason
        }
    }

    /// Insert a freshly dialed connection once the runtime's socket registry
    /// tracks it. A path a VPN transition removed while it connected (or a
    /// full registry) closes it instead, reports it, and fails the
    /// acquisition locally (#156). `target` is what the request asked for,
    /// sanitized here. A dedicated tunnel arrives already marked: once the
    /// lock below is released, any caller can see it.
    private func insertDialedConnection(_ connection: PooledUpstreamConnection, target: String, selects: Bool) throws {
        connection.transitionTicket = try sockets.register(
            connection.channel, route: .upstream,
            target: SensitiveValueSanitizer.observableTarget(target), upstream: connection.proxy.endpoint
        )
        lock.withLockVoid {
            let admitted = allConnections.count + pendingConnectionCount
            releaseReservationLocked()
            connection.inUse = true
            insertConnectionLocked(connection)
            preconditionCapacityLocked(maxConnections: admitted)
            if selects { lastSelectedUpstreamID = connection.proxy.id }
        }
        // A connection that closes (a sweep, the upstream, a timeout) leaves
        // the pool at once instead of holding a slot until it is next picked.
        let id = connection.id
        connection.channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            self.lock.withLockVoid { self.removeConnectionLocked(id: id) }
        }
    }

    /// The data-path connect budget.
    private var dataPathConnectTimeout: TimeAmount {
        Self.dataPathConnectTimeout(
            configured: configProvider().upstreamConnectTimeoutSeconds, minimum: minimumConnectTimeout
        )
    }

    /// `configured`, clamped to `minimum ... maximumUpstreamConnectTimeout`,
    /// kept to the nanosecond: a whole-millisecond truncation here would turn a
    /// configured 1.001 seconds into 1 second. The clamp keeps the documented
    /// minimum and maximum; the value itself was admitted by validation, so the
    /// nanosecond conversion's precondition holds.
    static func dataPathConnectTimeout(configured: TimeInterval, minimum: TimeInterval) -> TimeAmount {
        let seconds = min(max(configured, minimum), HealthSection.maximumUpstreamConnectTimeout)
        return .nanoseconds(DurationUnits.runtimeNanoseconds(seconds))
    }

    /// Dials on `loop`, and on any loop of the group without one. A loop that cannot hold a socket is no loop to
    /// dial on: tests hand the pool client channels on NIO's testing loops.
    private func upstreamProxyBootstrap(
        on loop: EventLoop?,
        connectTimeout: TimeAmount? = nil,
        channelInitializer: (@Sendable (Channel) -> EventLoopFuture<Void>)? = nil
    ) -> ClientBootstrap {
        let keepalive = TCPKeepaliveConfig.default
        let pinned = loop.flatMap { loop in ClientBootstrap(validatingGroup: loop).map { (bootstrap: $0, loop: loop) } }
        let bootstrap = (pinned?.bootstrap ?? ClientBootstrap(group: group))
            .resolver(AddressFamilyAwareResolver(group: pinned?.loop ?? group, proxyAddresses: proxyAddresses))
            .connectTimeout(connectTimeout ?? dataPathConnectTimeout)
            .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .channelOption(ChannelOptions.tcpNoDelay, value: 1)
            .channelOption(ChannelOptions.tcpOption(TCPKeepaliveOption.keepIdle), value: CInt(keepalive.keepIdleSeconds))
            .channelOption(ChannelOptions.tcpOption(TCPKeepaliveOption.keepInterval), value: CInt(keepalive.keepIntervalSeconds))
            .channelOption(ChannelOptions.tcpOption(TCPKeepaliveOption.keepCount), value: CInt(keepalive.keepCountProbes))

        if let channelInitializer {
            return bootstrap.channelInitializer(channelInitializer)
        }
        return bootstrap
    }

    private func connectToUpstreamProxy(
        _ proxy: UpstreamProxy,
        on loop: EventLoop?,
        connectTimeout: TimeAmount? = nil,
        channelInitializer: (@Sendable (Channel) -> EventLoopFuture<Void>)? = nil
    ) -> EventLoopFuture<Channel> {
        let makeBootstrap: @Sendable () -> ClientBootstrap = { [weak self] in
            guard let self else {
                return ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            }
            return self.upstreamProxyBootstrap(on: loop, connectTimeout: connectTimeout, channelInitializer: channelInitializer)
        }

        return makeBootstrap()
            .connect(host: proxy.host, port: proxy.port)
            .flatMap { [weak self] channel in
                guard let self else {
                    return channel.eventLoop.makeSucceededFuture(channel)
                }
                if channel.remoteAddress == nil {
                    self.logger.log(.warning, "Half-open upstream proxy channel detected for \(proxy.endpoint) (remoteAddress nil, localAddress \(String(describing: channel.localAddress))); falling back to explicit IPv4 connect", category: .proxy)
                }
                return Self.applyHalfOpenUpstreamFallback(
                    upstreamChannel: channel,
                    proxy: proxy,
                    on: channel.eventLoop,
                    proxyAddresses: self.proxyAddresses,
                    ipv4Reconnect: { address in
                        self.logger.log(.info, "Half-open upstream fallback: reconnecting to \(proxy.endpoint) via IPv4 \(address)", category: .proxy)
                        return makeBootstrap()
                            .connect(to: address)
                            .hop(to: channel.eventLoop)
                    }
                )
            }
    }

    package static func applyHalfOpenUpstreamFallback(
        upstreamChannel: Channel,
        proxy: UpstreamProxy,
        on eventLoop: EventLoop,
        proxyAddresses: ProxyAddressLookup? = nil,
        ipv4Reconnect: @escaping @Sendable (SocketAddress) -> EventLoopFuture<Channel>
    ) -> EventLoopFuture<Channel> {
        HalfOpenChannelFallback.apply(
            upstreamChannel: upstreamChannel,
            host: proxy.host,
            port: proxy.port,
            on: eventLoop,
            proxyAddresses: proxyAddresses,
            ipv4Reconnect: ipv4Reconnect
        )
    }

    /// One attempt's view of its upstream: the upstream it runs on, the half-open probe its selection took, if
    /// any, and the breaker reset epoch it started under. Only `attempt` and a prewarm dial make one.
    private struct UpstreamAttempt {
        let proxy: UpstreamProxy
        let probe: UpstreamCircuitBreaker.HalfOpenProbe?
        let resetEpoch: UInt64
    }

    private func selectProxy(from config: ProxyConfig, for route: UpstreamRoute) -> UpstreamAttempt? {
        let proxies = config.enabledUpstreams, left = proxies.filter { !route.hasAsked($0) }
        guard !left.isEmpty else { return nil }
        let result: (selection: UpstreamAttempt, emission: PendingTransitionEmission?) = lock.withLock {
            syncUpstreamStatesLocked(with: proxies)
            let now = Date.now
            let selected: UpstreamProxy
            let claim: UpstreamCircuitBreaker.ProbeClaim?
            switch selectableProxiesLocked(from: left, now: now) {
            case .candidates(let candidates):
                selected = chooseProxyLocked(from: candidates)
                claim = breakers[selected.id]?.claimProbe(now: now)
            case .longestOpen(let fallback):
                selected = fallback
                claim = breakers[fallback.id]?.forceHalfOpen()
            case .allProbing:
                let index = min(preferredProxyIndex, left.count - 1)
                return (UpstreamAttempt(proxy: left[index], probe: nil, resetEpoch: breakerResetEpoch), nil)
            }
            lastSelectedUpstreamID = selected.id
            if let selectedIndex = proxies.firstIndex(where: { $0.id == selected.id }) {
                preferredProxyIndex = selectedIndex
            }
            let emission = claim?.transition.map {
                PendingTransitionEmission(transition: $0, name: selected.name, endpoint: selected.endpoint)
            }
            return (UpstreamAttempt(proxy: selected, probe: claim?.probe, resetEpoch: breakerResetEpoch), emission)
        }
        if let emission = result.emission {
            publishEmission(emission)
        }
        return result.selection
    }

    private func bufferedExchange(
        on attempt: UpstreamAttempt,
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        allowRetry: Bool,
        preferFreshConnection: Bool,
        authSource: String?,
        connectTimeout: TimeAmount? = nil,
        isHealthCheck: Bool = false
    ) -> EventLoopFuture<UpstreamExchangeResponse> {
        let proxy = attempt.proxy
        let start = Date()
        let exchange: EventLoopFuture<UpstreamExchangeResponse> = acquireHTTPConnection(
            for: proxy,
            target: head.uri,
            preferFreshConnection: preferFreshConnection,
            connectTimeout: connectTimeout
        ).flatMap { [weak self] connection in
            guard let self else {
                return connection.channel.eventLoop.makeFailedFuture(ConnectionPoolError.invalidResponse)
            }
            return self.attributingRetirement(
                self.performBufferedExchange(head: head, requestBody: requestBody, connection: connection, proxy: proxy, authSource: authSource),
                connection: connection
            )
                .flatMapErrorThrowing { error in
                    if isHealthCheck, connection.hasIdled, ConnectionPoolError.isUpstreamResponseTimedOut(error) {
                        throw ConnectionPoolError.idleConnectionSilent
                    }
                    throw error
                }
                .flatMap { response in
                    self.recordAnswer(from: response.upstream, latencyMS: Int(Date().timeIntervalSince(start) * 1_000))
                    return connection.channel.eventLoop.makeSucceededFuture(response)
                }
        }
        // Note: this `.flatMapError` is on the outer chain (`acquireConnection +
        // performBufferedExchange`), not just on `performBufferedExchange`'s
        // result. That's deliberate: connect-refused failures from
        // `acquireConnection` (e.g. upstream-down case in `pm-sim
        // upstream-flap`) must also feed `recordFailure` so the breaker can
        // trip. Pre-extraction the chain was nested and connect failures
        // bypassed the breaker entirely — a real-world bug, not just a
        // scenario quirk.
        return exchange.flatMapError { [weak self] (error: Error) -> EventLoopFuture<UpstreamExchangeResponse> in
            // `self?.group...makeFailedFuture(error)`
            // is unreachable here — `guard let self else` fires precisely
            // when `self` is nil, so the `??` left side always evaluates to
            // nil. The propagation that actually happens is `return exchange`
            // (which is already in a failed state because we got here via
            // `flatMapError`). Simplifying makes the intent obvious.
            guard let self else { return exchange }
            let shouldRetry = allowRetry
                && Self.isIdempotentMethod(head.method)
                && Self.isRetryableConnectionError(error)
            if shouldRetry {
                self.logger.log(.debug, "Retrying idempotent request via fresh connection after upstream reset (\(proxy.endpoint)).", category: .proxy)
                return self.bufferedExchange(
                    on: attempt,
                    head: head,
                    requestBody: requestBody,
                    allowRetry: false,
                    preferFreshConnection: true,
                    authSource: authSource,
                    connectTimeout: connectTimeout,
                    isHealthCheck: isHealthCheck
                )
            }
            self.recordExchangeError(error, for: attempt, origin: ExchangeOrigin(head))
            return self.group.next().makeFailedFuture(error)
        }
    }

    private func performBufferedExchange(
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        connection: PooledUpstreamConnection,
        proxy: UpstreamProxy,
        authSource: String?
    ) -> EventLoopFuture<UpstreamExchangeResponse> {
        let auth = connection.authenticationState()
        let promise = connection.channel.eventLoop.makePromise(of: UpstreamExchangeResponse.self)
        let handler = HTTPExchangeHandler(
            connection: connection,
            authenticatorProvider: self.authenticatorProvider,
            originalHead: head,
            body: requestBody,
            isAuthenticated: auth.authenticated,
            authSource: authSource,
            authHandshakeLimiter: authHandshakeLimiter,
            authLimitProvider: authHandshakeLimits,
            eventSink: eventSink,
            responseTimeout: upstreamResponseTimeout,
            responsePromise: promise
        )

        return connection.channel.pipeline.addHandler(handler).flatMap {
            handler.start()
            return promise.futureResult
        }.flatMapError { error in
            promise.fail(error)
            self.logger.log(.warning, "Exchange via \(proxy.endpoint) failed: \(error.displayDescription)", category: .proxy)
            connection.channel.close(mode: .all, promise: nil)
            self.lock.withLockVoid {
                self.removeConnectionLocked(id: connection.id)
            }
            return connection.channel.eventLoop.makeFailedFuture(error)
        }.flatMap { response in
            connection.markAuthenticated(since: auth.generation, authMethod: response.authMethod)
            self.release(connection, keepAlive: response.head.isKeepAlive)
            return connection.channel.eventLoop.makeSucceededFuture(response)
        }
    }

    private func performStreamingExchange(
        head: HTTPRequestHead,
        requestBody: HTTPRequestBody?,
        clientChannel: Channel,
        connection: PooledUpstreamConnection,
        proxy: UpstreamProxy,
        authSource: String?,
        exchange: ProxyExchange?,
        onResponseHead: @escaping () -> Void
    ) -> EventLoopFuture<StreamingExchangeResult> {
        let auth = connection.authenticationState()
        let promise = connection.channel.eventLoop.makePromise(of: StreamingExchangeResult.self)
        let handler = HTTPExchangeHandler(
            connection: connection,
            authenticatorProvider: self.authenticatorProvider,
            originalHead: head,
            body: requestBody,
            isAuthenticated: auth.authenticated,
            authSource: authSource,
            authHandshakeLimiter: authHandshakeLimiter,
            authLimitProvider: authHandshakeLimits,
            eventSink: eventSink,
            clientChannel: clientChannel,
            responseTimeout: upstreamResponseTimeout,
            streamingPromise: promise, exchange: exchange,
            onResponseHead: onResponseHead
        )

        return connection.channel.pipeline.addHandler(handler).flatMap {
            handler.start()
            return promise.futureResult
        }.flatMapError { error in
            promise.fail(error)
            // The caller reports every failure once: `HTTPProxyHandler`
            // emits `upstream.exchange_failed` (or `request.client_closed`
            // for a hang-up) and derives its log line from the event.
            connection.channel.close(mode: .all, promise: nil)
            self.lock.withLockVoid {
                self.removeConnectionLocked(id: connection.id)
            }
            return connection.channel.eventLoop.makeFailedFuture(error)
        }.flatMap { result in
            connection.markAuthenticated(since: auth.generation, authMethod: result.authMethod)
            self.release(connection, keepAlive: result.keepAlive)
            return connection.channel.eventLoop.makeSucceededFuture(result)
        }
    }

    /// A streamed response's head is the upstream's answer to the half-open probe `attempt` holds (#279); the
    /// probe does not wait for a stream that lasts as long as its client reads.
    private func recordProbeAnswered(by attempt: UpstreamAttempt) {
        guard let probe = attempt.probe else { return }
        let transition = lock.withLock { breakers[attempt.proxy.id]?.recordProbeAnswered(probe) }
        if let transition {
            emitTransition(transition, for: attempt.proxy)
        }
    }

    /// `latencyMS` is nil for an error reply: it clears what counted against the upstream, and changes neither its rank nor the active one.
    private func recordAnswer(from proxy: UpstreamProxy, latencyMS: Int?) {
        var emittedTransition: UpstreamCircuitBreaker.Transition?
        lock.withLockVoid {
            syncUpstreamStatesLocked(with: configProvider().enabledUpstreams)
            var breaker = breakers[proxy.id] ?? UpstreamCircuitBreaker()
            if let latencyMS {
                emittedTransition = breaker.recordSuccess(latencyMS: latencyMS)
                lastSelectedUpstreamID = proxy.id
            } else {
                emittedTransition = breaker.recordAnswer()
            }
            breakers[proxy.id] = breaker
            if namesCurrentEndpointLocked(proxy) { silences[proxy.id] = nil }
        }
        if let emittedTransition {
            emitTransition(emittedTransition, for: proxy)
        }
    }

    /// Feeds the breaker from a failed exchange or tunnel (#197). A response timeout is a silence on
    /// `origin`, which counts only across origins. An error reply to a CONNECT never counts against the
    /// upstream: opening a site it blocks must not move other requests off it (decision 0075). A local refusal counts nothing.
    /// Nothing counts when a breaker reset came after `attempt` started: the reset forgave the path it ran on.
    /// A 407 passed on under `AuthenticationMode.none` counts nothing either: the upstream works, and opening the breaker would hide
    /// that it wants a sign-in.
    private func recordExchangeError(_ error: Error, for attempt: UpstreamAttempt, origin: ExchangeOrigin) {
        if ConnectionPoolError.isUpstreamSignInRequest(error) {
            return
        } else if ConnectionPoolError.isErrorReply(error) {
            recordAnswer(from: attempt.proxy, latencyMS: nil)
        } else if ConnectionPoolError.isUpstreamResponseTimedOut(error) {
            recordSilence(for: attempt, origin: origin)
        } else if ConnectionPoolError.isUpstreamAnswer(error) {
            recordFailure(of: attempt, answered: true, origin: origin.description)
        } else if !ConnectionPoolError.isLocalNonUpstreamFailure(error) {
            recordFailure(of: attempt, answered: false, origin: origin.description)
        }
    }

    /// A completion about an endpoint this id no longer names says nothing about the current one.
    private func namesCurrentEndpointLocked(_ proxy: UpstreamProxy) -> Bool {
        upstreamIdentities[proxy.id]?.endpoint == proxy.endpoint
    }

    private func recordSilence(for attempt: UpstreamAttempt, origin: ExchangeOrigin) {
        let proxy = attempt.proxy
        let config = configProvider()
        let thresholds = breakerThresholds(from: config)
        var stale = false
        let counted: (origins: [ExchangeOrigin], transition: UpstreamCircuitBreaker.Transition?)? = lock.withLock {
            syncUpstreamStatesLocked(with: config.enabledUpstreams)
            guard attempt.resetEpoch == breakerResetEpoch else {
                stale = true
                return nil
            }
            guard namesCurrentEndpointLocked(proxy) else { return nil }
            var ledger = silences[proxy.id] ?? UpstreamSilences()
            let counts = ledger.recordSilence(origin: origin)
            silences[proxy.id] = ledger
            guard counts, breakers[proxy.id]?.state != .open else { return nil }
            return (ledger.origins, recordFailureLocked(for: proxy, thresholds: thresholds))
        }
        if stale { reportStaleFailure(of: attempt, origin: origin.description, verdict: "silence") }
        guard let counted else { return }
        let origins = counted.origins.map(\.description)
        eventSink?(RuntimeEvent(
            kind: .health, event: "upstream.silence_counted",
            detail: "upstream=\(proxy.name) endpoint=\(proxy.endpoint) origin=\(origin) origins=\(origins.joined(separator: ","))"
        ))
        logger.log(.notice, "Upstream \(proxy.name) answered nothing for \(origins.count) origins (\(origins.joined(separator: ", "))); counting the silence as a failure.", category: .network)
        if let transition = counted.transition {
            emitTransition(transition, for: proxy)
        }
    }

    /// `origin` names what the attempt asked for in the stale-failure report: an exchange's origin, or `prewarm`.
    private func recordFailure(of attempt: UpstreamAttempt, answered: Bool, origin: String) {
        let proxy = attempt.proxy
        let config = configProvider()
        let thresholds = breakerThresholds(from: config)
        var stale = false
        let emittedTransition: UpstreamCircuitBreaker.Transition? = lock.withLock {
            syncUpstreamStatesLocked(with: config.enabledUpstreams)
            guard attempt.resetEpoch == breakerResetEpoch else {
                stale = true
                return nil
            }
            if answered, namesCurrentEndpointLocked(proxy) { silences[proxy.id] = nil }
            return recordFailureLocked(for: proxy, thresholds: thresholds)
        }
        if stale { reportStaleFailure(of: attempt, origin: origin, verdict: "failure") }
        if let emittedTransition {
            emitTransition(emittedTransition, for: proxy)
        }
    }

    private func reportStaleFailure(of attempt: UpstreamAttempt, origin: String, verdict: String) {
        let event = RuntimeEvent(
            kind: .health, event: "upstream.stale_failure_dropped",
            detail: "upstream=\(attempt.proxy.name) endpoint=\(attempt.proxy.endpoint) origin=\(origin) verdict=\(verdict)"
        )
        eventSink?(event)
        logger.log(.info, "Upstream \(attempt.proxy.name)'s \(verdict) for \(origin) came from an attempt that started before the breakers were reset; not counting it.", category: .network)
    }

    private func recordFailureLocked(for proxy: UpstreamProxy, thresholds: BreakerThresholds) -> UpstreamCircuitBreaker.Transition? {
        var breaker = breakers[proxy.id] ?? UpstreamCircuitBreaker()
        let transition = breaker.recordFailure(
            now: Date(),
            threshold: thresholds.failureThreshold,
            windowSeconds: thresholds.windowSeconds,
            baseOpenInterval: thresholds.baseOpenInterval,
            maxOpenInterval: thresholds.maxOpenInterval
        )
        breakers[proxy.id] = breaker
        return transition
    }

    /// Reset every upstream's circuit breaker to closed without touching its
    /// EWMA latency, and drop the silences recorded on the old path. Called by
    /// `ProxyOrchestrator` after a VPN flap recovers
    /// (`.reasserting → .connected`) so the next request through each upstream
    /// gets an honest first attempt instead of being rejected by an open
    /// circuit that was tripped on the now-stale flap-network path.
    ///
    /// Latency stats (EWMA) are preserved by the breaker's `reset(_:_:)`
    /// because the upstream itself didn't change, only the path through the
    /// kernel did. See `docs/design-vpn-flap-resilience.md` § "Pool Hardening".
    package func resetCircuitsAfterFlap() {
        let baseOpenInterval = breakerThresholds(from: configProvider()).baseOpenInterval
        var pending: [PendingTransitionEmission] = []
        lock.withLockVoid {
            syncUpstreamStatesLocked(with: configProvider().enabledUpstreams)
            breakerResetEpoch += 1
            silences.removeAll()
            for (id, var breaker) in breakers {
                if let transition = breaker.reset(reason: .vpnFlapRecovered, baseOpenInterval: baseOpenInterval) {
                    let identity = upstreamIdentities[id]
                    pending.append(PendingTransitionEmission(
                        transition: transition,
                        name: identity?.name ?? "unknown",
                        endpoint: identity?.endpoint ?? "unknown"
                    ))
                }
                breakers[id] = breaker
            }
        }
        for emission in pending {
            publishEmission(emission)
        }
    }

    private func syncUpstreamStatesLocked(with proxies: [UpstreamProxy]) {
        let allowedIDs = Set(proxies.map(\.id))
        breakers = breakers.filter { allowedIDs.contains($0.key) }
        silences = silences.filter { allowedIDs.contains($0.key) }
        upstreamIdentities = upstreamIdentities.filter { allowedIDs.contains($0.key) }
        for proxy in proxies {
            if breakers[proxy.id] == nil {
                breakers[proxy.id] = UpstreamCircuitBreaker()
            }
            // Refresh identity on every sync; the user may have renamed an
            // upstream or moved it to a new host without changing its UUID.
            if let known = upstreamIdentities[proxy.id], known.endpoint != proxy.endpoint {
                silences[proxy.id] = nil
            }
            upstreamIdentities[proxy.id] = (proxy.name, proxy.endpoint)
        }
    }

    /// Container selection and the flap reset use to publish
    /// breaker transitions OUTSIDE the pool lock. The fields are pre-
    /// resolved (`name` + `endpoint` already looked up while still holding
    /// the lock) so the publish path is purely a `eventSink?` + `logger.log`
    /// fan-out — no further state lookups, no further locking.
    private struct PendingTransitionEmission {
        let transition: UpstreamCircuitBreaker.Transition
        let name: String
        let endpoint: String
    }

    private enum Selectable {
        /// Closed breakers and those whose probe slot may be taken now.
        case candidates([UpstreamProxy])
        /// None of those: the longest-opened breaker, to force half-open.
        case longestOpen(UpstreamProxy)
        case allProbing
    }

    private func selectableProxiesLocked(from proxies: [UpstreamProxy], now: Date) -> Selectable {
        var candidates: [UpstreamProxy] = []
        var fallback: UpstreamProxy?
        var fallbackOpenedAt = Date.distantFuture

        for proxy in proxies {
            let breaker = breakers[proxy.id] ?? UpstreamCircuitBreaker()
            if breaker.state == .closed || breaker.mayProbe(now: now) {
                candidates.append(proxy)
            } else if breaker.state == .open {
                let openedAt = breaker.lastOpenedAt ?? .distantFuture
                if openedAt < fallbackOpenedAt {
                    fallback = proxy
                    fallbackOpenedAt = openedAt
                }
            }
        }

        if !candidates.isEmpty { return .candidates(candidates) }
        return fallback.map(Selectable.longestOpen) ?? .allProbing
    }

    private func chooseProxyLocked(from proxies: [UpstreamProxy]) -> UpstreamProxy {
        guard proxies.count > 1 else { return proxies[0] }

        selectionCounter += 1
        let preferredIndex = min(preferredProxyIndex, max(0, proxies.count - 1))
        let firstIndex = (preferredIndex + selectionCounter) % proxies.count
        let secondIndex = (preferredIndex + (selectionCounter * 7) + 1) % proxies.count

        let first = proxies[firstIndex]
        let second = proxies[secondIndex]
        let firstScore = breakers[first.id]?.ewmaLatencyMS ?? Double.greatestFiniteMagnitude
        let secondScore = breakers[second.id]?.ewmaLatencyMS ?? Double.greatestFiniteMagnitude
        return firstScore <= secondScore ? first : second
    }

    // MARK: - Circuit breaker helpers

    private struct BreakerThresholds {
        var failureThreshold: Int
        var windowSeconds: TimeInterval
        var baseOpenInterval: TimeInterval
        var maxOpenInterval: TimeInterval
    }

    private func breakerThresholds(from config: ProxyConfig) -> BreakerThresholds {
        // All four thresholds live on `HealthSection`. The defaults preserve
        // the legacy hardcoded values (5 / 30 s / 300 s), so existing configs
        // that don't carry the keys still behave identically.
        BreakerThresholds(
            failureThreshold: config.circuitFailureThreshold,
            windowSeconds: config.circuitBreakerWindowSeconds,
            baseOpenInterval: config.circuitBaseOpenIntervalSeconds,
            maxOpenInterval: config.circuitMaxOpenIntervalSeconds
        )
    }

    /// Fan a breaker transition out to the runtime event log + the local
    /// `logger`. Used by `recordSuccess` / `recordFailure` (which still
    /// operate on a known `UpstreamProxy` and call this directly after
    /// releasing the lock).
    private func emitTransition(
        _ transition: UpstreamCircuitBreaker.Transition,
        for proxy: UpstreamProxy
    ) {
        publishEmission(PendingTransitionEmission(
            transition: transition,
            name: proxy.name,
            endpoint: proxy.endpoint
        ))
    }

    /// Side-effect-only publish path. Pre-resolved emission (no state
    /// lookups, no locking) so it's safe to call from any context — most
    /// importantly from inside a `lock.withLock` *immediately after* the
    /// lock is released. Single funnel for both the recordSuccess /
    /// recordFailure direct-emit paths and the deferred-emit paths
    /// (`selectProxy`, `resetCircuitsAfterFlap`) that batch transitions
    /// to publish outside the pool lock.
    private func publishEmission(_ emission: PendingTransitionEmission) {
        let event: RuntimeEvent
        let logMessage: String
        let name = emission.name
        let endpoint = emission.endpoint
        switch emission.transition {
        case let .opened(reason, consecutiveFailures, openInterval):
            let reasonTag: String
            switch reason {
            case .thresholdReached: reasonTag = "threshold"
            case .probeFailed: reasonTag = "probe_failed"
            }
            event = RuntimeEvent(
                kind: .health,
                event: "upstream.circuit_opened",
                detail: "upstream=\(name) endpoint=\(endpoint) reason=\(reasonTag) failures=\(consecutiveFailures) openInterval=\(Int(openInterval))s"
            )
            logMessage = "Upstream \(name) circuit opened (\(reasonTag), \(Int(openInterval))s backoff)."
        case let .halfOpened(elapsedSeconds):
            event = RuntimeEvent(
                kind: .health,
                event: "upstream.circuit_half_opened",
                detail: "upstream=\(name) endpoint=\(endpoint) openForSeconds=\(Int(elapsedSeconds))"
            )
            logMessage = "Upstream \(name) circuit half-open (probe armed, was open \(Int(elapsedSeconds))s)."
        case let .closed(reason):
            let reasonTag: String
            switch reason {
            case .probeSuccess: reasonTag = "probe_success"
            case let .reset(resetReason):
                switch resetReason {
                case .vpnFlapRecovered: reasonTag = "reset_vpn_flap"
                case .daemonRestart: reasonTag = "reset_daemon_restart"
                case .manualOverride: reasonTag = "reset_manual"
                }
            }
            event = RuntimeEvent(
                kind: .health,
                event: "upstream.circuit_closed",
                detail: "upstream=\(name) endpoint=\(endpoint) reason=\(reasonTag)"
            )
            logMessage = "Upstream \(name) circuit closed (\(reasonTag))."
        }
        eventSink?(event)
        logger.log(.notice, logMessage, category: .network)
    }

    /// Removes the expired idle connections and returns them; the caller
    /// closes them once the lock is released.
    private func pruneExpiredIdleConnectionsLocked(now: Date) -> [PooledUpstreamConnection] {
        let expiredIDs = allConnections.values.compactMap { connection in
            (!connection.inUse && isConnectionExpired(connection, now: now)) ? connection.id : nil
        }
        return retireConnectionsLocked(ids: Set(expiredIDs))
    }

    /// Removes `ids` from the pool and returns the connections removed. The
    /// choice of `ids` and this removal belong in one hold of the lock: in
    /// between, an acquisition could hand out a connection being retired.
    /// The caller closes the returned channels after releasing the lock, so
    /// no close callback can run under it.
    private func retireConnectionsLocked(ids: Set<UUID>) -> [PooledUpstreamConnection] {
        let retired = ids.compactMap { allConnections[$0] }
        removeConnectionsLocked(ids: ids)
        return retired
    }

    private func insertConnectionLocked(_ connection: PooledUpstreamConnection) {
        allConnections[connection.id] = connection
        connectionIDsByChannel[ObjectIdentifier(connection.channel)] = connection.id
    }

    private func removeConnectionLocked(id: UUID) {
        if let connection = allConnections.removeValue(forKey: id) {
            connectionIDsByChannel.removeValue(forKey: ObjectIdentifier(connection.channel))
        }
        idleConnections = idleConnections.mapValues { connections in
            connections.filter { $0.id != id }
        }
    }

    private func removeConnectionsLocked(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            if let connection = allConnections.removeValue(forKey: id) {
                connectionIDsByChannel.removeValue(forKey: ObjectIdentifier(connection.channel))
            }
        }
        idleConnections = idleConnections.mapValues { connections in
            connections.filter { !ids.contains($0.id) }
        }
    }

    private func releaseReservationLocked() {
        precondition(pendingConnectionCount > 0,
                     "ConnectionPool completed an unreserved dial. Release each slot once, on insertion or failure (#429).")
        pendingConnectionCount -= 1
    }

    private func preconditionCapacityLocked(maxConnections: Int) {
        precondition(
            allConnections.count + pendingConnectionCount <= maxConnections,
            "ConnectionPool exceeded its admitted capacity. Reserve under the live limit and transfer the slot on insertion (#429)."
        )
    }

    private func isConnectionExpired(_ connection: PooledUpstreamConnection, now: Date) -> Bool {
        now.timeIntervalSince(connection.createdAt) >= Self.maxConnectionAgeSeconds
    }

    package static func streamingResponseInterruptedDetail(uri: String, upstream: String, cause: Error) -> String {
        "uri=\(SensitiveValueSanitizer.observableTarget(uri)) upstream=\(upstream) cause=\(cause.displayDescription)"
    }

    package static func streamingResponseInterruptedEvent(uri: String, upstream: String, cause: Error) -> RuntimeEvent {
        RuntimeEvent(
            kind: .connection,
            event: "streaming.response_interrupted",
            detail: streamingResponseInterruptedDetail(uri: uri, upstream: upstream, cause: cause)
        )
    }

    package static func upstreamResponseTimedOutEvent(uri: String, upstream: String) -> RuntimeEvent {
        RuntimeEvent(
            kind: .connection,
            event: "upstream.response_timeout",
            detail: "uri=\(SensitiveValueSanitizer.observableTarget(uri)) upstream=\(upstream)"
        )
    }

    static func isIdempotentMethod(_ method: HTTPMethod) -> Bool {
        switch method {
        case .GET, .HEAD, .OPTIONS, .TRACE:
            return true
        default:
            return false
        }
    }

    private static func isRetryableConnectionError(_ error: Error) -> Bool {
        // A sweep closed it because routing left that path (#148), or the
        // pool refused it locally; the message fallback below would
        // otherwise match a "closed".
        if ConnectionPoolError.isLocalNonUpstreamFailure(error) { return false }
        if isConnectionReset(error) { return true }
        let message = error.localizedDescription.lowercased()
        return message.contains("connection reset")
            || message.contains("broken pipe")
            || message.contains("closed")
    }

    /// PAC fallback must not turn a credential or policy refusal into a retry by matching its error text.
    static func isConnectionReset(_ error: Error) -> Bool {
        if let error = error as? IOError {
            return [ECONNRESET, EPIPE, ETIMEDOUT].contains(error.errnoCode)
        }
        switch error as? ChannelError {
        case .eof, .ioOnClosedChannel, .alreadyClosed: return true
        default: return false
        }
    }
}

/// Protocol-based 2-step HTTP exchange with optional response streaming.
/// Buffered mode (health checks): accumulates full response, resolves bufferedPromise.
/// Streaming mode (proxy traffic): forwards non-407 response parts directly to clientChannel.
private final class HTTPExchangeHandler: ChannelDuplexHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias InboundOut = HTTPClientResponsePart
    typealias OutboundIn = HTTPClientRequestPart
    typealias OutboundOut = HTTPClientRequestPart

    private enum Phase {
        case awaitingChallenge
        case awaitingFinal
    }

    private let connection: PooledUpstreamConnection
    private let authenticatorProvider: (UpstreamProxy) throws -> ProxyAuthenticator
    private let originalHead: HTTPRequestHead
    private let originalBody: HTTPRequestBody?
    private let isAuthenticated: Bool
    private let authSource: String?
    private let authHandshakeLimiter: AuthHandshakeLimiter
    private let authLimitProvider: @Sendable () -> AuthHandshakeLimiter.Limits
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let responseTimeout: TimeAmount

    private let clientChannel: Channel?
    private let bufferedPromise: EventLoopPromise<UpstreamExchangeResponse>?
    private let streamingPromise: EventLoopPromise<StreamingExchangeResult>?
    /// Told when a streamed response's head reaches the client.
    private let onResponseHead: (() -> Void)?

    private var phase: Phase
    private var responseHead: HTTPResponseHead?
    private var responseBody = ByteBufferAllocator().buffer(capacity: 0)
    private var challengeHeaders: [String] = []
    private var ctx: ChannelHandlerContext?
    private var isStreaming = false
    /// Set once a streamed response's `.end` has gone to the client. From
    /// there the client's write decides the exchange, and the upstream
    /// closing, which is how a response with no length ends, no longer can.
    private var streamedResponseEnded = false
    /// The response parts read while the proxy's identity proof is checked, nil otherwise. Reads are paused, so one read
    /// cycle bounds them.
    private var heldParts: [InboundIn]?
    private var closedWhileHeld: (any Error)?
    private var proxyChecked = false
    private var authenticator: ProxyAuthenticator?
    private var lastAuthMethod: String?
    /// `AuthenticationMode.none`: a 407 is the client's response, not a challenge to answer.
    private var passesChallenges = false
    private var authPermit: AuthHandshakePermit?
    private var backpressure: HTTPResponseBackpressureController?
    private let exchange: ProxyExchange?
    private var responseTimeoutTask: Scheduled<Void>?
    private var completed = false

    init(
        connection: PooledUpstreamConnection,
        authenticatorProvider: @escaping (UpstreamProxy) throws -> ProxyAuthenticator,
        originalHead: HTTPRequestHead,
        body: HTTPRequestBody?,
        isAuthenticated: Bool,
        authSource: String?,
        authHandshakeLimiter: AuthHandshakeLimiter,
        authLimitProvider: @escaping @Sendable () -> AuthHandshakeLimiter.Limits,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        responseTimeout: TimeAmount,
        responsePromise: EventLoopPromise<UpstreamExchangeResponse>
    ) {
        self.connection = connection
        self.authenticatorProvider = authenticatorProvider
        self.originalHead = originalHead
        self.originalBody = body
        self.isAuthenticated = isAuthenticated
        self.authSource = authSource
        self.authHandshakeLimiter = authHandshakeLimiter
        self.authLimitProvider = authLimitProvider
        self.eventSink = eventSink
        self.responseTimeout = responseTimeout
        self.clientChannel = nil
        self.bufferedPromise = responsePromise
        self.streamingPromise = nil
        self.exchange = nil
        self.onResponseHead = nil
        self.phase = isAuthenticated ? .awaitingFinal : .awaitingChallenge
    }

    init(
        connection: PooledUpstreamConnection,
        authenticatorProvider: @escaping (UpstreamProxy) throws -> ProxyAuthenticator,
        originalHead: HTTPRequestHead,
        body: HTTPRequestBody?,
        isAuthenticated: Bool,
        authSource: String?,
        authHandshakeLimiter: AuthHandshakeLimiter,
        authLimitProvider: @escaping @Sendable () -> AuthHandshakeLimiter.Limits,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?,
        clientChannel: Channel,
        responseTimeout: TimeAmount,
        streamingPromise: EventLoopPromise<StreamingExchangeResult>, exchange: ProxyExchange?,
        onResponseHead: @escaping () -> Void
    ) {
        self.connection = connection
        self.authenticatorProvider = authenticatorProvider
        self.originalHead = originalHead
        self.originalBody = body
        self.isAuthenticated = isAuthenticated
        self.authSource = authSource
        self.authHandshakeLimiter = authHandshakeLimiter
        self.authLimitProvider = authLimitProvider
        self.eventSink = eventSink
        self.responseTimeout = responseTimeout
        self.clientChannel = clientChannel
        self.bufferedPromise = nil
        self.streamingPromise = streamingPromise
        self.exchange = exchange
        self.onResponseHead = onResponseHead
        self.phase = isAuthenticated ? .awaitingFinal : .awaitingChallenge
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.ctx = context
        if let clientChannel {
            backpressure = HTTPResponseBackpressureController(
                clientChannel: clientChannel, upstreamChannel: context.channel, eventSink: eventSink, exchange: exchange
            )
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        backpressure?.complete()
        backpressure = nil
        responseTimeoutTask?.cancel()
        responseTimeoutTask = nil
        self.ctx = nil
    }

    func start() {
        guard let ctx else {
            failPromises(ConnectionPoolError.invalidResponse)
            return
        }
        if isAuthenticated {
            sendRequest(authHeader: nil, context: ctx)
        } else {
            guard beginAuthHandshake(host: connection.proxy.endpoint) else {
                failPromises(ConnectionPoolError.authHandshakeLimitExceeded)
                return
            }
            nonisolated(unsafe) let provider = self.authenticatorProvider
            let upstream = self.connection.proxy
            let host = upstream.host
            let eventLoop = ctx.eventLoop
            let handler = self
            nonisolated(unsafe) let capturedCtx = ctx
            Task { @Sendable in
                do {
                    let auth = try provider(upstream)
                    if auth is NoSignInAuthenticator {
                        eventLoop.execute {
                            // No handshake follows, so the permit goes back before the request is sent.
                            handler.finishAuthHandshake()
                            handler.authenticator = auth
                            handler.passesChallenges = true
                            handler.lastAuthMethod = NoSignInAuthenticator.method
                            handler.sendRequest(authHeader: nil, context: capturedCtx)
                        }
                        return
                    }
                    let token = try await AuthCredentialRetry.shared.initialToken(
                        from: auth, host: host, outageKey: upstream.endpoint, eventSink: handler.eventSink
                    )
                    eventLoop.execute {
                        handler.authenticator = auth
                        handler.recordAuthMethod(fromHeader: token)
                        handler.sendRequest(authHeader: token, context: capturedCtx)
                    }
                } catch {
                    eventLoop.execute { handler.failPromises(error) }
                }
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !completed, !streamedResponseEnded, closedWhileHeld == nil else { return }
        let part = unwrapInboundIn(data)
        // The decoder finishes a close-delimited response from inside
        // channelInactive. Admit a genuine EOF, never a local close (#432).
        // Check before queueing parts for proxy identity verification.
        if case .end = part, !context.channel.isActive, let reason = connection.retirement {
            interrupt(reason)
            return
        }
        if heldParts != nil {
            heldParts?.append(part)
            return
        }
        if case .head(let head) = part, head.status != .proxyAuthenticationRequired, let authenticator, !proxyChecked {
            proxyChecked = true
            let headers = head.headers["Proxy-Authenticate"]
            if carriesNegotiateToken(headers) {
                verifyProxy(authenticator, headers: headers, holding: part, context: context)
                return
            }
            // Without a token there is nothing to compute, so this stays on the loop.
            do {
                _ = try authenticator.verifyProxyIdentity(headerValues: headers, host: connection.proxy.host)
            } catch {
                failPromises(error)
                context.close(promise: nil)
                return
            }
        }
        receive(part, context: context)
    }

    /// Holds the response back until the proxy's proof checks out. The response timeout keeps running meanwhile.
    private func verifyProxy(
        _ authenticator: ProxyAuthenticator, headers: [String], holding part: InboundIn, context: ChannelHandlerContext
    ) {
        heldParts = [part]
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        let host = connection.proxy.host
        let eventLoop = context.eventLoop
        let handler = NIOLoopBound(self, eventLoop: eventLoop)
        let ctx = context.loopBound
        Task { @Sendable [eventSink] in
            let outcome = await AuthCredentialRetry.shared.proof(from: authenticator, headers: headers, host: host, eventSink: eventSink)
            eventLoop.execute { handler.value.finishVerifyingProxy(outcome, context: ctx.value) }
        }
    }

    private func finishVerifyingProxy(_ outcome: Result<ProxyIdentityProof, any Error>, context: ChannelHandlerContext) {
        let parts = heldParts ?? []
        let closed = closedWhileHeld
        heldParts = nil
        closedWhileHeld = nil
        guard !completed else { return }
        if case .failure(let error) = outcome {
            failPromises(error)
            context.close(promise: nil)
            return
        }
        // Before the parts are played: a slow client pauses reads again while they are written.
        if closed == nil {
            context.channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
        }
        for part in parts { receive(part, context: context) }
        if let closed { interrupt(closed) }
    }

    private func receive(_ part: InboundIn, context: ChannelHandlerContext) {
        switch part {
        case .head(let head):
            responseHead = head
            if head.status == .proxyAuthenticationRequired, passesChallenges {
                (authenticator as? NoSignInAuthenticator)?.signInRequested(host: connection.proxy.endpoint)
            }
            if head.status == .proxyAuthenticationRequired, !passesChallenges {
                // The challenge cannot be answered before its body ends, so the body gets a deadline of its own.
                resetResponseTimeout(context: context)
                challengeHeaders = head.headers["Proxy-Authenticate"]
            } else {
                finishAuthHandshake()
                cancelResponseTimeout()
            }
            if head.status != .proxyAuthenticationRequired || passesChallenges, let clientChannel {
                isStreaming = true
                exchange?.select(connection.proxy.endpoint, authMethod: resolvedAuthMethod())
                cancelResponseTimeout()
                var clientHead = head
                HTTPHopByHopHeaders.sanitizeForwardedResponseHeaders(&clientHead.headers)
                if let backpressure {
                    backpressure.write(.head(clientHead), flush: false)
                } else {
                    clientChannel.write(HTTPServerResponsePart.head(clientHead), promise: nil)
                }
                onResponseHead?()
            }
        case .body(var buffer):
            if isStreaming, let clientChannel {
                if let backpressure {
                    backpressure.write(.body(.byteBuffer(buffer)), flush: true)
                } else {
                    clientChannel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
                }
            } else {
                responseBody.writeBuffer(&buffer)
            }
        case .end(let trailers):
            if isStreaming, let clientChannel {
                streamedResponseEnded = true
                nonisolated(unsafe) let ctx = context
                // The client write completes on the client channel's loop.
                // Handler state is confined to this loop, so hop back before
                // touching it; `handlerRemoved` runs here too.
                let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                    ctx.eventLoop.assertInEventLoop()
                    self.backpressure?.complete()
                    ctx.pipeline.removeHandler(self, promise: nil)
                    switch result {
                    case .success:
                        self.succeedStreaming(StreamingExchangeResult(
                            upstream: self.connection.proxy,
                            keepAlive: self.responseHead?.isKeepAlive ?? false,
                            authMethod: self.resolvedAuthMethod()
                        ))
                    case .failure:
                        // The upstream answered in full; only the write to
                        // the client failed, so the client has gone.
                        self.failPromises(ConnectionPoolError.clientClosedDuringResponse)
                    }
                }
                // Trailers ride `.end` — dropping them here silently breaks
                // chunked responses that carry them (gRPC-Web status, digest
                // trailers). The direct path already forwards them.
                if let backpressure {
                    backpressure.write(.end(trailers), flush: true)
                        .hop(to: context.eventLoop).whenComplete(finish)
                } else {
                    clientChannel.writeAndFlush(HTTPServerResponsePart.end(trailers))
                        .hop(to: context.eventLoop).whenComplete(finish)
                }
            } else {
                handleEnd(context: context)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        interrupt(error)
        context.close(promise: nil)
    }

    /// A peer that closes cleanly raises no error, only this. Without it an
    /// upstream that closed a kept-alive connection just as a request was
    /// written to it left the exchange pending for good: `handlerRemoved`
    /// cancels the response timeout, and nothing else completes the promise,
    /// so the caller never returned and the pool slot was never released.
    /// A response delimited by the close has already ended by the time this
    /// arrives, because the decoder sits ahead of this handler, but a streamed
    /// one is not `completed` yet: its `.end` is still being written on the
    /// client's loop. `streamedResponseEnded` covers that gap. `.eof` is what
    /// the pool retries an idempotent request on.
    func channelInactive(context: ChannelHandlerContext) {
        interrupt(ChannelError.eof)
        context.fireChannelInactive()
    }

    private func interrupt(_ error: Error) {
        guard !completed, !streamedResponseEnded else { return }
        // The response may be complete in the held parts; they are played first.
        if heldParts != nil {
            closedWhileHeld = closedWhileHeld ?? error
            return
        }
        if isStreaming {
            backpressure?.complete()
            eventSink?(ConnectionPool.streamingResponseInterruptedEvent(
                uri: originalHead.uri,
                upstream: connection.proxy.endpoint,
                cause: connection.retirement ?? error
            ))
            clientChannel?.close(mode: .all, promise: nil)
            failPromises(ConnectionPoolError.streamingResponseInterrupted)
        } else {
            failPromises(error)
        }
    }

    private func failPromises(_ error: Error) {
        guard !completed else { return }
        completed = true
        cancelResponseTimeout()
        backpressure?.complete()
        finishAuthHandshake()
        bufferedPromise?.fail(error)
        streamingPromise?.fail(error)
    }

    private func succeedBuffered(_ response: UpstreamExchangeResponse) {
        guard !completed else { return }
        completed = true
        cancelResponseTimeout()
        finishAuthHandshake()
        bufferedPromise?.succeed(response)
    }

    private func succeedStreaming(_ result: StreamingExchangeResult) {
        guard !completed else { return }
        completed = true
        cancelResponseTimeout()
        finishAuthHandshake()
        streamingPromise?.succeed(result)
    }

    private func handleEnd(context: ChannelHandlerContext) {
        guard let head = responseHead else {
            failPromises(ConnectionPoolError.invalidResponse)
            return
        }

        if head.status != .proxyAuthenticationRequired || passesChallenges {
            context.pipeline.removeHandler(self, promise: nil)
            succeedBuffered(
                UpstreamExchangeResponse(
                    head: head,
                    body: responseBody,
                    upstream: connection.proxy,
                    authMethod: resolvedAuthMethod()
                )
            )
            return
        }

        // The answer's own send arms the next deadline; computing it (a Kerberos ticket) is not the upstream's wait.
        cancelResponseTimeout()
        switch phase {
        case .awaitingChallenge:
            guard let auth = self.authenticator else {
                failPromises(ConnectionPoolError.authenticationRejected)
                context.close(promise: nil)
                return
            }
            let headers = challengeHeaders
            let host = connection.proxy.host
            let eventLoop = context.eventLoop
            let handler = self
            nonisolated(unsafe) let ctx = context
            Task { @Sendable in
                do {
                    // nil here means the authenticator has no token to send. Since we're
                    // inside a 407 response, the proxy still demands auth — this is a rejection.
                    // (Successful mutual-auth completion arrives as 200, not 407; see RFC 4559 §4.)
                    guard let response = try await AuthCredentialRetry.shared.challenge(
                        from: auth, headers: headers, host: host, eventSink: handler.eventSink
                    ) else {
                        eventLoop.execute {
                            handler.failPromises(ConnectionPoolError.authenticationRejected)
                            ctx.close(promise: nil)
                        }
                        return
                    }
                    eventLoop.execute {
                        handler.phase = .awaitingFinal
                        handler.responseHead = nil
                        handler.responseBody.clear()
                        handler.challengeHeaders = []
                        handler.recordAuthMethod(fromHeader: response)
                        handler.sendRequest(authHeader: response, context: ctx)
                    }
                } catch {
                    eventLoop.execute {
                        handler.failPromises(error)
                        ctx.close(promise: nil)
                    }
                }
            }

        case .awaitingFinal:
            // Nil on an already-authenticated connection: no handshake of
            // ours sent credentials, so none were rejected.
            authenticator?.credentialsRejected(host: connection.proxy.host)
            failPromises(ConnectionPoolError.authenticationRejected)
            context.close(promise: nil)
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
        // Streaming a long response must not keep a Kerberos worker alive.
        authenticator = nil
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

    private func sendRequest(authHeader: String?, context: ChannelHandlerContext) {
        guard var head = upstreamHead(for: originalHead) else {
            failPromises(ConnectionPoolError.invalidResponse)
            context.close(promise: nil)
            return
        }
        if let authHeader {
            recordAuthMethod(fromHeader: authHeader)
            head.headers.replaceOrAdd(name: "Proxy-Authorization", value: authHeader)
        }

        context.write(wrapOutboundOut(.head(head)), promise: nil)
        nonisolated(unsafe) let ctx = context
        let endRequest: @Sendable () -> Void = {
            self.resetResponseTimeout(context: ctx)
            ctx.writeAndFlush(self.wrapOutboundOut(.end(nil))).whenFailure { error in
                self.interrupt(error)
                ctx.close(promise: nil)
            }
        }
        guard let body = originalBody else {
            endRequest()
            return
        }
        body.writeClientBody(context: ctx).whenComplete { result in
            switch result {
            case .success:
                endRequest()
            case .failure(let error):
                self.interrupt(error)
                ctx.close(promise: nil)
            }
        }
    }

    private func resolvedAuthMethod() -> String? {
        lastAuthMethod ?? connection.authMethod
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

    private func resetResponseTimeout(context: ChannelHandlerContext) {
        cancelResponseTimeout()
        nonisolated(unsafe) let ctx = context
        responseTimeoutTask = ctx.eventLoop.scheduleTask(in: responseTimeout) { [weak self] in
            guard let self else { return }
            self.eventSink?(ConnectionPool.upstreamResponseTimedOutEvent(
                uri: self.originalHead.uri,
                upstream: self.connection.proxy.endpoint
            ))
            self.failPromises(ConnectionPoolError.upstreamResponseTimedOut)
            ctx.close(promise: nil)
        }
    }

    private func cancelResponseTimeout() {
        responseTimeoutTask?.cancel()
        responseTimeoutTask = nil
    }

    private func upstreamHead(for head: HTTPRequestHead) -> HTTPRequestHead? {
        var updated = head
        guard HTTPRequestTarget.isSafeHTTPRequestTarget(updated.uri) else { return nil }

        if !updated.uri.contains("://"), let host = updated.headers.first(name: "Host") {
            guard HTTPRequestTarget.isSafeHTTPHostHeader(host) else { return nil }
            updated.uri = "http://\(host)\(updated.uri)"
        }
        HTTPHopByHopHeaders.sanitizeForwardedRequestHeaders(&updated.headers)
        return updated
    }
}
