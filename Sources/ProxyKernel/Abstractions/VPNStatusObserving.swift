// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers

/// Producer interface for `VPNObservedState` events. Production implementation
/// is `VPNStatusMonitor`; `FakeVPNStatusObserver` is the test/sim injection
/// point. AGENTS.md "always route side effects behind a protocol" — this is
/// what lets `pm-sim` exercise the orchestrator transition table without
/// touching the kernel's SCDynamicStore.
package protocol VPNStatusObserving: AnyObject, Sendable {
    /// Set by the consumer (`AppState`) before `start()`. Implementations may
    /// invoke this on any queue; consumers are expected to hop to the right
    /// isolation context (`@RuntimeActor` for orchestrator integration).
    func setOnChange(_ onChange: @Sendable @escaping (VPNObservedState) -> Void)

    /// Set by the host before `start()`: where the observer reports how it
    /// read, such as a store it could not read, with the level to log it at.
    /// Any queue.
    func setOnEvent(_ onEvent: @Sendable @escaping (RuntimeEvent, LogLevel) -> Void)

    /// Begin observing. Idempotent — calling twice without an intervening
    /// `stop()` is a no-op.
    func start()

    /// Stop observing and release any kernel resources (SCDynamicStore handles,
    /// timers). Idempotent.
    func stop()

    /// Read the tunnels now and deliver the verdict as any reading would. A
    /// wake or a path change can hide a change no notification reported; the
    /// verdict comes from a reading, never a guess. Any thread. Does nothing
    /// while stopped, and a request a stop overtakes reads nothing.
    func requestReconcile(_ reason: VPNReconcileReason)

    /// The utun carrying the observer's current `.connected` verdict, or nil
    /// when the state is anything else or the observer cannot name one.
    /// Consumers read it inside their `onChange` handler, where it describes
    /// the state just delivered. Observers with no interface to name (the
    /// fake, a path-monitor fallback) take the default.
    var connectedInterfaceName: String? { get }

    /// Every utun the observer has not declared gone, flapping ones included,
    /// in name order. Read inside `onChange`, like `connectedInterfaceName`.
    var liveInterfaceNames: [String] { get }
}

/// What asked an observer of the dynamic store for a reading outside its own
/// schedule: the VPN observer (`vpn.reconcile_requested reason=`) and the
/// pushed-resolver observer (`dns.network_reading_requested reason=`).
package enum VPNReconcileReason: String, Sendable {
    case systemWake = "system_wake"
    case networkPath = "network_path"
}

extension VPNStatusObserving {
    /// An observer with nothing of its own to report.
    package func setOnEvent(_ onEvent: @Sendable @escaping (RuntimeEvent, LogLevel) -> Void) {}
}

/// Test/sim injection point. Drives the orchestrator's VPN-state plumbing
/// without involving SCDynamicStore. Use `emit(_:)` to feed synthetic
/// `VPNObservedState` events; the consumer's `onChange` closure fires
/// synchronously on the calling thread.
package final class FakeVPNStatusObserver: VPNStatusObserving, @unchecked Sendable {
    private let onChangeBox = NIOLockedValueBox<(@Sendable (VPNObservedState) -> Void)?>(nil)
    private let startedBox = NIOLockedValueBox<Bool>(false)
    private let interfaceBox = NIOLockedValueBox<String?>(nil)
    private let liveInterfacesBox = NIOLockedValueBox<[String]>([])
    private let primedBox = NIOLockedValueBox<VPNObservedState?>(nil)
    private let deliveredAsStoppedBox = NIOLockedValueBox<VPNObservedState?>(nil)
    private let requestsBox = NIOLockedValueBox<(count: Int, last: VPNReconcileReason?)>((0, nil))
    private let reconciledBox = NIOLockedValueBox<VPNObservedState?>(nil)

    package init() {}

    /// Whether `start()` has been called since the last `stop()`.
    package var isObserving: Bool { startedBox.withLockedValue { $0 } }

    /// Settable so a test can name the tunnel behind a `.connected` it is
    /// about to emit, and change it right after to stand in for a later
    /// transition's refresh.
    package var connectedInterfaceName: String? {
        get { interfaceBox.withLockedValue { $0 } }
        set { interfaceBox.withLockedValue { $0 = newValue } }
    }

    /// Settable so a test can name the live tunnels behind the state it is
    /// about to emit.
    package var liveInterfaceNames: [String] {
        get { liveInterfacesBox.withLockedValue { $0 } }
        set { liveInterfacesBox.withLockedValue { $0 = newValue } }
    }

    package func setOnChange(_ onChange: @Sendable @escaping (VPNObservedState) -> Void) {
        onChangeBox.withLockedValue { $0 = onChange }
    }

    /// The state `start()` reports, the way the production monitor reads the
    /// current tunnels when it starts. `nil`, the default, reports nothing.
    package var primedState: VPNObservedState? {
        get { primedBox.withLockedValue { $0 } }
        set { primedBox.withLockedValue { $0 = newValue } }
    }

    /// Delivers `primedState`, if any, on each stopped-to-started transition,
    /// on the calling thread. A repeated `start()` delivers nothing.
    package func start() {
        let wasStarted = startedBox.withLockedValue { started -> Bool in
            defer { started = true }
            return started
        }
        guard !wasStarted, let primed = primedState else { return }
        onChangeBox.withLockedValue { $0 }?(primed)
    }

    /// A state delivered from inside `stop()`, before it returns, then cleared. The production monitor lets a reading it
    /// is already publishing finish before its stop returns, so the owner's hop for that reading can land after the stop.
    package var deliveredAsStopped: VPNObservedState? {
        get { deliveredAsStoppedBox.withLockedValue { $0 } }
        set { deliveredAsStoppedBox.withLockedValue { $0 = newValue } }
    }

    package func stop() {
        let wasStarted = startedBox.withLockedValue { $0 }
        if wasStarted, let state = deliveredAsStoppedBox.withLockedValue({ state -> VPNObservedState? in
            defer { state = nil }
            return state
        }) {
            onChangeBox.withLockedValue { $0 }?(state)
        }
        startedBox.withLockedValue { $0 = false }
    }

    /// How many `requestReconcile` calls came while started, and the last one's reason.
    package var reconcileRequests: (count: Int, last: VPNReconcileReason?) { requestsBox.withLockedValue { $0 } }

    /// The state a `requestReconcile` reads, the way the production monitor
    /// reads the store when asked. `nil`, the default, reports nothing.
    package var reconciledState: VPNObservedState? {
        get { reconciledBox.withLockedValue { $0 } }
        set { reconciledBox.withLockedValue { $0 = newValue } }
    }

    package func requestReconcile(_ reason: VPNReconcileReason) {
        guard startedBox.withLockedValue({ $0 }) else { return }
        requestsBox.withLockedValue { $0 = ($0.count + 1, reason) }
        guard let state = reconciledState else { return }
        onChangeBox.withLockedValue { $0 }?(state)
    }

    /// Drive a synthetic state event. Only delivered if `start()` was called and
    /// `stop()` has not been called since — mirrors the production observer's
    /// gating so tests catch lifecycle bugs early. The closure runs on the
    /// calling thread.
    package func emit(_ state: VPNObservedState) {
        guard startedBox.withLockedValue({ $0 }) else { return }
        let callback = onChangeBox.withLockedValue { $0 }
        callback?(state)
    }
    /// Captures a callback already in flight when observation later stops.
    package func pendingDelivery(_ state: VPNObservedState) -> (@Sendable () -> Void)? {
        guard startedBox.withLockedValue({ $0 }),
              let callback = onChangeBox.withLockedValue({ $0 }) else { return nil }
        return { callback(state) }
    }

}
