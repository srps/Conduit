// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// One HTTP request (including its retries), CONNECT, Upgrade or SOCKS session. The client, pool and
/// relay can finish on different loops. The first terminal callback takes the record and closes the
/// active row, even if a listener restart has already cleared the display (#434).
package final class ProxyExchange: Sendable {
    private enum Phase { case collecting, routed, tunnel, clientGone, closed }

    private struct State {
        var phase = Phase.collecting
        var target = "<unparsed>"
        var scheme: ConnectionAuditRecord.Scheme
        var pac: String?
        var endpoint: String?
        var auth: String?
        var sent = 0
        var received = 0
    }

    let id = UUID()
    let startedAt = Date()
    private let start: NIODeadline
    private let clientAddress: String?
    private let sink: (any ConnectionAuditSink)?
    private let closed: @Sendable (UUID) -> Void
    private let completed: (@Sendable (RequestOutcome, String?) -> Void)?
    private let state: NIOLockedValueBox<State>

    init(
        scheme: ConnectionAuditRecord.Scheme, clientAddress: String?, sink: (any ConnectionAuditSink)?,
        start: NIODeadline = .now(), onClosed: @escaping @Sendable (UUID) -> Void,
        onCompleted: (@Sendable (RequestOutcome, String?) -> Void)? = nil
    ) {
        self.start = start
        self.clientAddress = clientAddress
        self.sink = sink
        self.closed = onClosed
        self.completed = onCompleted
        self.state = NIOLockedValueBox(State(scheme: scheme))
    }

    var auditing: Bool { sink != nil }

    /// The display may still show a proposed endpoint. A dial records the actual selection separately.
    func open(_ info: ActiveConnectionInfo, pac: PACRoutePlan, bypass: Bool, https: Bool = false) {
        let decision = auditing && !bypass ? pac.auditDecision : nil
        state.withLockedValue {
            guard $0.phase == .collecting else { return }
            $0.phase = .routed
            $0.target = info.destination
            $0.pac = decision
            if https { $0.scheme = .https }
        }
    }

    func select(_ endpoint: String, authMethod: String? = nil) {
        state.withLockedValue {
            $0.endpoint = endpoint
            $0.auth = authMethod
        }
    }

    func sent(_ count: Int) {
        guard auditing else { return }
        state.withLockedValue { $0.sent += min(count, Int.max - $0.sent) }
    }

    func received(_ count: Int) {
        guard auditing else { return }
        state.withLockedValue { $0.received += min(count, Int.max - $0.received) }
    }

    func observeRelayWrite(
        _ written: EventLoopFuture<Void>, count: Int, fromClient: Bool, remote: RequestFailureClass = .origin
    ) {
        if fromClient { sent(count) }
        written.whenComplete { result in
            switch result {
            case .success: if !fromClient { self.received(count) }
            case .failure: self.finish(.failed(fromClient ? remote : .client))
            }
        }
    }

    /// Metrics settle at the handshake. The audit stays open for the relay's bytes and duration.
    func established(_ endpoint: String, authMethod: String? = nil) {
        let first = state.withLockedValue { state in
            guard state.phase == .routed else { return false }
            state.endpoint = endpoint
            state.auth = authMethod
            state.phase = .tunnel
            return true
        }
        if first { completed?(.succeeded, endpoint) }
    }

    /// The client can leave while the upstream still has the end of the response to send.
    /// The record ends now. Only the handler that settles the response can report the upstream
    /// result and its event before publishing the request metric (#434, #433).
    func responseClientClosed(now: NIODeadline = .now()) {
        let cancelled = state.withLockedValue { state -> State? in
            guard state.phase == .routed else { return nil }
            state.phase = .clientGone
            return state
        }
        guard let cancelled else { return }
        record(cancelled, .failed(.client), now: now)
        closed(id)
    }

    func tunnelClosed(now: NIODeadline = .now()) {
        finish(.succeeded, requiresTunnel: true, now: now)
    }

    func finish(_ result: RequestOutcome, requiresTunnel: Bool = false, now: NIODeadline = .now()) {
        let terminal = state.withLockedValue { state -> State? in
            guard state.phase != .closed else { return nil }
            defer { state.phase = .closed }
            return state
        }
        guard let terminal else { return }
        if terminal.phase == .clientGone {
            completed?(.failed(.client), nil)
            return
        }
        let outcome: RequestOutcome = requiresTunnel && terminal.phase != .tunnel ? .failed(.client) : result
        record(terminal, outcome, now: now)
        if terminal.phase == .routed { completed?(outcome, outcome.succeeded ? terminal.endpoint : nil) }
        if terminal.phase != .collecting { closed(id) }
    }

    private func record(_ terminal: State, _ outcome: RequestOutcome, now: NIODeadline) {
        guard let sink else { return }
        let disposition: ConnectionAuditRecord.Outcome = switch outcome {
        case .succeeded: .success
        case .failed(let reason): .failure(reason: reason.rawValue)
        }
        sink.record(ConnectionAuditRecord(
            id: id, timestamp: startedAt, clientAddress: clientAddress, scheme: terminal.scheme,
            target: terminal.target, pacDecision: terminal.pac,
            chosenUpstream: terminal.endpoint.map(SensitiveValueSanitizer.observableTarget), authMethod: terminal.auth,
            bytesSent: terminal.sent, bytesReceived: terminal.received,
            durationMS: max(0, Int((now - start).nanoseconds / 1_000_000)), outcome: disposition
        ))
    }
}

private extension PACRoutePlan {
    /// Only accepted routes in effective order. Never retain the PAC source, rejected text or proxy credentials.
    var auditDecision: String? {
        switch self {
        case .noOpinion, .upstreamsOnly: return nil
        case .direct: return "DIRECT"
        case .proxies(let chain, let direct):
            var routes = chain.map { "PROXY \(SensitiveValueSanitizer.observableTarget($0.endpoint))" }
            if direct { routes.append("DIRECT") }
            return routes.joined(separator: "; ")
        }
    }
}
