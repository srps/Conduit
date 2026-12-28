// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore

/// Whether a trusted-network match may be used now (decision 0061). After a wake or a path change the match is withheld
/// until a reading of the network's DNS taken after it lands. A lookup that would use the match waits for that reading,
/// at most `freshReadingWait` from the last withholding; past it the hold has expired and the lookup goes on at once as on
/// an untrusted network, until the reading lands. The coordinator withholds and opens; the expiry runs off the owner, so
/// a busy owner does not stretch the wait.
///
/// At most one waiter per lookup in flight, which the forwarder caps.
package final class NetworkTrustHold: @unchecked Sendable {
    /// How long a lookup waits for the fresh reading. A requested reading lands within milliseconds; a path burst asks for
    /// one at each material change.
    package static let freshReadingWait: TimeAmount = .seconds(2)

    package enum Phase: Hashable, Sendable {
        case open
        case waiting
        case expired
    }

    private let lock = NSLock()
    private var phase = Phase.open
    /// Counts withholdings, so an expiry armed by an earlier one does nothing.
    private var generation: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var nextWaiter: UInt64 = 0

    package init() {}

    package var current: Phase { lock.withLock { phase } }

    /// Lookups waiting now.
    package var waiterCount: Int { lock.withLock { waiters.count } }

    /// Whether the match may be used: true once the hold is open, false once it has expired or the lookup was cancelled.
    /// A lookup woken by an open that a new withholding has already overtaken waits again.
    package func trustInEffect() async -> Bool {
        while true {
            // Decide and reserve a waiter from one observation. A second read could mistake a new hold for expiry.
            let (observed, id) = lock.withLock {
                if phase == .waiting { nextWaiter &+= 1 }
                return (phase, nextWaiter)
            }
            guard !Task.isCancelled else { return false }
            guard observed == .waiting else { return observed == .open }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let waits: Bool = lock.withLock {
                        guard !Task.isCancelled, phase == .waiting else { return false }
                        waiters[id] = continuation
                        return true
                    }
                    if !waits { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { waiters.removeValue(forKey: id) }?.resume()
            }
        }
    }

    /// Starts a wait, or restarts one, and returns its generation for `expire`.
    func withhold() -> UInt64 {
        lock.withLock {
            generation &+= 1
            phase = .waiting
            return generation
        }
    }

    /// Ends the wait of `generation` untrusted, unless a later withholding or an open came first. Returns whether it did.
    func expire(_ generation: UInt64) -> Bool {
        move(to: .expired) { $0 == .waiting && self.generation == generation }
    }

    func open() {
        _ = move(to: .open) { _ in true }
    }

    private func move(to next: Phase, if allowed: (Phase) -> Bool) -> Bool {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>]? in
            guard allowed(phase) else { return nil }
            phase = next
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        guard let resumed else { return false }
        for continuation in resumed { continuation.resume() }
        return true
    }
}
