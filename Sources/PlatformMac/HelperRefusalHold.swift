// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

/// Holds the helper's refusal of this build (an `unauthorized` refusal under `HelperCallerRefusal.messagePrefix`), so a burst of
/// privileged work asks the helper once rather than once per command. While held, a call within `recheckInterval` of the last ask fails with the held refusal without
/// reaching the helper; the first call after it asks again. A status read that finds the helper serving (`observe`), or a call that
/// succeeds, releases the hold, as does a read that finds no helper installed. A refusal of this user, and `noConsoleUser`, can end
/// with a console switch rather than a reinstall, and are never held.
package final class HelperRefusalHold: PrivilegeClient, @unchecked Sendable {
    /// At most one exchange per interval with a helper that refuses this caller. Its answer changes only when the helper is
    /// reinstalled, and the status read that follows an install from Settings releases the hold at once.
    package static let recheckInterval: Duration = .seconds(60)

    private struct Held {
        var message: String
        var askedAt: ContinuousClock.Instant
    }

    private let base: any PrivilegeClient
    private let eventSink: @Sendable (RuntimeEvent) -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var held: Held?

    package init(
        base: any PrivilegeClient,
        eventSink: @escaping @Sendable (RuntimeEvent) -> Void,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.base = base
        self.eventSink = eventSink
        self.now = now
    }

    package var isHolding: Bool { lock.withLock { held != nil } }

    package func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        try ask(operation.rawValue) { try base.execute(operation, values: values) }
    }

    package func execute(batch: [PrivilegedBatchStep]) throws {
        guard let first = batch.first else { return }
        try ask(first.operation.rawValue) { try base.execute(batch: batch) }
    }

    package func dnsRelayStatus() throws -> DNSRelayStatus? {
        try ask("dns-relay-status") { try base.dnsRelayStatus() }
    }

    package func vpnDNSOverride(_ request: VPNDNSOverrideRequest) throws -> VPNDNSOverrideReply {
        try ask("vpn-dns-override") { try base.vpnDNSOverride(request) }
    }

    /// A helper status read. One that finds the helper serving, or not installed, releases the hold. Only a refused command starts
    /// one: a status read is never the evidence that commands are refused.
    package func observe(_ status: HelperToolPrivilegeClient.Status) {
        switch status {
        case .installed, .updateAvailable, .notInstalled:
            release(trigger: "status")
        case .callerNotAccepted, .unauthorized, .outdated, .notResponding, .busy, .waitingForConsoleUser:
            break
        }
    }

    private func ask<T>(_ command: String, _ body: () throws -> T) throws -> T {
        if let message = withheld() {
            throw PrivilegeClientError.refused(.unauthorized, message)
        }
        let result: T
        do {
            result = try body()
        } catch PrivilegeClientError.refused(.unauthorized, let message) where message.hasPrefix(HelperCallerRefusal.messagePrefix) {
            hold(message: message, command: command)
            throw PrivilegeClientError.refused(.unauthorized, message)
        }
        release(trigger: "answer")
        return result
    }

    /// The held message when this call must not ask. A call past the interval is the recheck, and restarts it, so concurrent callers
    /// send one ask between them.
    private func withheld() -> String? {
        lock.withLock {
            guard var current = held else { return nil }
            let instant = now()
            if current.askedAt.duration(to: instant) < Self.recheckInterval { return current.message }
            current.askedAt = instant
            held = current
            return nil
        }
    }

    private func hold(message: String, command: String) {
        let began = lock.withLock {
            defer { held = Held(message: message, askedAt: now()) }
            return held == nil
        }
        guard began else { return }
        eventSink(RuntimeEvent(
            kind: .auth,
            event: "auth.privilege_helper_refusal_held",
            detail: "command=\(command) recheck_seconds=\(Self.recheckInterval.components.seconds)"
        ))
    }

    private func release(trigger: String) {
        let ended = lock.withLock {
            defer { held = nil }
            return held != nil
        }
        guard ended else { return }
        eventSink(RuntimeEvent(kind: .auth, event: "auth.privilege_helper_refusal_released", detail: "trigger=\(trigger)"))
    }
}
