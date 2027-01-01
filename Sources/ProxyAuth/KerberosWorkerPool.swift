// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel

/// FB26136647. Each attempt that builds an authenticator can lose an allocation
/// inside Heimdal, even if the proxy never answers. Charge starts, not successful
/// handshakes. A session pins its original process until its last leg.
package final class KerberosWorkerPool: @unchecked Sendable {
    private let launcher: any KerberosWorkerLaunching
    private let limit: Int
    private let events: WorkerEvents
    private let lock = NSLock()
    private var current: Generation?
    private weak var draining: Generation?
    private var starts = 0

    package init(
        launcher: any KerberosWorkerLaunching,
        maximumStarts: Int = HandshakeWire.maximumStarts,
        eventSink: (@Sendable (RuntimeEvent) -> Void)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.launcher = launcher
        self.limit = min(max(1, maximumStarts), HandshakeWire.maximumStarts)
        self.events = WorkerEvents(sink: eventSink, gate: RuntimeEventRepeatGate(now: now))
    }

    package func makeContext() -> any GSSTokenProvider { WorkerContext(pool: self) }

    /// Called off the event loop, under the parent GSS initiator gate. Retire
    /// at most one live generation at a time. When both are still busy, fail
    /// new work rather than grow the pool or break an in-flight proof.
    fileprivate func reserve(host: String) throws -> Lease {
        try lock.withLock {
            let replaced = current?.failed == true
            let rotate = starts >= limit
            if replaced {
                current = nil
            } else if rotate, let worker = current {
                if worker.busy {
                    guard draining == nil || draining?.failed == true else { throw KerberosWorkerFailure.capacity }
                    draining = worker
                }
                current = nil
            }
            if current == nil {
                let channel = try launcher.launch()
                current = Generation(channel: channel, events: events)
                events.started(reason: replaced ? "replacement" : rotate ? "rotation" : "initial", starts: starts)
                starts = 0
            }
            guard let current, current.admit() else { throw KerberosWorkerFailure.capacity }
            starts += 1
            return Lease(worker: current, id: UInt32(starts), host: host)
        }
    }

    fileprivate func report(_ failure: KerberosWorkerFailure, host: String) {
        events.failed(failure, host: KerberosTicketRecoveryReply.isValidHost(host) ? host : "invalid")
    }
}

private struct WorkerEvents: Sendable {
    let sink: (@Sendable (RuntimeEvent) -> Void)?
    let gate: RuntimeEventRepeatGate

    func started(reason: String, starts: Int) {
        guard let held = gate.admit(host: "runtime", reason: reason) else { return }
        sink?(RuntimeEvent(kind: .auth, event: "auth.kerberos_worker_started",
                           detail: "reason=\(reason) previous_starts=\(starts) suppressed=\(held)"))
    }

    func failed(_ failure: KerberosWorkerFailure, host: String) {
        guard let held = gate.admit(host: host, reason: failure.rawValue) else { return }
        sink?(RuntimeEvent(kind: .auth, event: "auth.kerberos_worker_failed",
                           detail: "host=\(host) reason=\(failure.rawValue) suppressed=\(held)"))
    }
}

private struct Lease: Sendable {
    let worker: Generation
    let id: UInt32
    let host: String
}

private final class Generation: @unchecked Sendable {
    private let channel: any KerberosWorkerChannel
    private let events: WorkerEvents
    private let state = NSLock()
    private var lost = false
    private var occupied = 0
    private let initiation = NSLock()
    private let finish = DispatchQueue(label: "io.github.srps.Conduit.kerberos.finish", qos: .userInitiated)

    init(channel: any KerberosWorkerChannel, events: WorkerEvents) {
        self.channel = channel
        self.events = events
    }

    var busy: Bool { state.withLock { occupied > 0 } }
    var failed: Bool { state.withLock { lost } }

    func admit() -> Bool {
        state.withLock {
            guard !lost, occupied < HandshakeWire.maximumContexts else { return false }
            occupied += 1
            return true
        }
    }

    func release() { state.withLock { occupied -= 1 } }

    /// ARC can drop a cancelled or proof-less handshake on a NIO event loop.
    /// No socket I/O or wait there. Every queued discard keeps its admission
    /// until it completes, bounding this queue by maximumContexts.
    func discard(id: UInt32, host: String) {
        finish.async { [self] in
            defer { release() }
            guard !failed else { return }
            do {
                _ = try exchange(.discard, id: id)
            } catch {
                events.failed(error as? KerberosWorkerFailure ?? .framing, host: host)
            }
        }
    }

    func generate(_ op: HandshakeWire.Operation, id: UInt32, host: String) throws -> Data? {
        try initiation.withLock {
            switch try exchange(op, id: id) {
            case .token(let data): return data
            case .kerberos(let error):
                if case .serviceTicketUnavailable(let target, _, _, _) = error, target != host {
                    invalidate()
                    throw KerberosWorkerFailure.framing
                }
                let diagnosed = try KerberosMechDiagnoser.shared.annotate(error) { _ in
                    guard case .diagnosis(let status) = try exchange(.probe, id: id) else {
                        throw KerberosWorkerFailure.framing
                    }
                    return status
                }
                throw diagnosed
            default: throw KerberosWorkerFailure.framing
            }
        }
    }

    func verify(_ token: Data, id: UInt32) throws {
        try finish.sync {
            switch try exchange(.verify(token), id: id) {
            case .finished: return
            case .rejected(let error): throw error
            case .kerberos(let error): throw error
            default: throw KerberosWorkerFailure.framing
            }
        }
    }

    private func exchange(_ operation: HandshakeWire.Operation, id: UInt32) throws -> HandshakeWire.Result {
        guard !failed else { throw KerberosWorkerFailure.disconnected }
        do {
            let frame = try HandshakeWire.pack(HandshakeWire.Request(id: id, operation: operation))
            let response = try channel.exchange(frame, on: operation.lane)
            let reply = try HandshakeWire.unpack(HandshakeWire.Reply.self, response)
            guard reply.id == id else { throw KerberosWorkerFailure.framing }
            if case .token(let data) = reply.result, (data?.count ?? 0) > HandshakeWire.maximumTokenBytes {
                throw KerberosWorkerFailure.framing
            }
            switch (operation, reply.result) {
            case (_, .failure(let error)): throw error
            case (.begin, .token), (.challenge, .token), (.probe, .diagnosis), (.verify, .finished),
                 (.verify, .rejected), (.discard, .finished), (.begin, .kerberos),
                 (.challenge, .kerberos), (.verify, .kerberos):
                return reply.result
            default: throw KerberosWorkerFailure.framing
            }
        } catch {
            // Never replay a token or read a late response as the next reply.
            invalidate()
            throw error as? KerberosWorkerFailure ?? .framing
        }
    }

    private func invalidate() {
        let first = state.withLock { let first = !lost; lost = true; return first }
        if first { channel.close() }
    }

    deinit { invalidate() }
}

/// One instance per handshake. A fresh bare Negotiate challenge starts a new
/// lease, whereas a continuation or a proof is valid only on its original one.
private final class WorkerContext: GSSTokenProvider, @unchecked Sendable {
    private let pool: KerberosWorkerPool
    private let lock = NSLock()
    private var lease: Lease?

    init(pool: KerberosWorkerPool) { self.pool = pool }

    func generateToken(host: String, inputToken: Data?) throws -> Data? {
        try lock.withLock {
            do {
                let op: HandshakeWire.Operation
                if let inputToken, !inputToken.isEmpty {
                    guard inputToken.count <= HandshakeWire.maximumTokenBytes else { throw KerberosWorkerFailure.framing }
                    op = .challenge(inputToken)
                } else {
                    discard()
                    guard KerberosTicketRecoveryReply.isValidHost(host) else { throw KerberosWorkerFailure.framing }
                    lease = try pool.reserve(host: host)
                    op = .begin(host)
                }
                guard let lease, lease.host == host else { throw KerberosWorkerFailure.context }
                do {
                    return try lease.worker.generate(op, id: lease.id, host: host)
                } catch {
                    // A failed operation consumes the server context.
                    self.lease = nil
                    lease.worker.release()
                    throw error
                }
            } catch let error as KerberosAuthError {
                throw error
            } catch {
                discard()
                let failure = error as? KerberosWorkerFailure ?? .launch
                pool.report(failure, host: host)
                throw failure
            }
        }
    }

    func verifyAcceptor(host: String, token: Data) throws {
        try lock.withLock {
            guard let lease, lease.host == host else {
                discard()
                throw ProxyIdentityRejected.noContext
            }
            guard (1...HandshakeWire.maximumTokenBytes).contains(token.count) else {
                discard()
                throw ProxyIdentityRejected.malformed
            }
            defer {
                self.lease = nil
                lease.worker.release()
            }
            do {
                try lease.worker.verify(token, id: lease.id)
            } catch let error as KerberosWorkerFailure {
                pool.report(error, host: host)
                throw ProxyIdentityRejected.worker(error)
            }
        }
    }

    private func discard() {
        guard let lease else { return }
        self.lease = nil
        lease.worker.discard(id: lease.id, host: lease.host)
    }

    func resetContext() { lock.withLock { discard() } }
    deinit { discard() }
}
