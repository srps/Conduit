// SPDX-License-Identifier: Apache-2.0
import Dispatch
import Foundation
import NIOConcurrencyHelpers
import ProxyKernel
import SystemConfiguration

/// Producer of the current pushed-resolver set. Mirrors `VPNStatusObserving`
/// and `NetworkPathObserving`. The production observer is
/// `PushedResolverMonitor`; `FakePushedResolverObserver` in
/// `PlatformFakes.swift` is the injection point.
package protocol PushedResolverObserving: AnyObject, Sendable {
    /// Called with the whole current reading on every change, never a delta,
    /// on any queue; the consumer hops to its own isolation. A reading with
    /// no resolvers is valid; one with a `failure` says the store could not
    /// be created, subscribed to or read, and its `failedAttempts` how many
    /// times in a row.
    func setOnChange(_ onChange: @Sendable @escaping (PushedResolverReading) -> Void)

    /// Set by the host before `start()`: where the observer reports a reading
    /// it was asked for, with the level to log it at. Any queue.
    func setOnEvent(_ onEvent: @Sendable @escaping (RuntimeEvent, LogLevel) -> Void)

    /// Reads the store now and delivers the reading as any reading would, so
    /// a change no notification reported, across a wake or a path change, is
    /// read. Any thread. Does nothing while stopped, and a request a stop
    /// overtakes reads nothing.
    func requestReconcile(_ reason: VPNReconcileReason)

    /// How many reads of the store have begun, failed ones included. A read numbered above a value taken now begins
    /// after it (decision 0061).
    var readsBegun: UInt64 { get }

    /// Set by the host before `start()`: called with a read's number once the read has ended and its reading, if it
    /// differed, has been delivered to `onChange`. Not called for a read a stop overtook. Any queue.
    func setOnRead(_ onRead: @Sendable @escaping (UInt64) -> Void)

    /// Set by the host before `start()`: called with whether Conduit's own DNS entry (decision 0082) is in the store, at the first
    /// good read and on each change. Any queue.
    func setOnEntry(_ onEntry: @Sendable @escaping (Bool) -> Void)

    /// Reads the store once and reports it, then observes. Idempotent.
    func start()

    /// Stops observing and releases the store. Idempotent.
    func stop()
}

/// `PushedResolverObserving` over `SCDynamicStore`, read-only. Watches the
/// per-service DNS, IPv4 and IPv6 keys and the global DNS and IPv4 keys, and on each
/// notification takes one `SCDynamicStoreCopyMultiple` of the service keys and
/// parses it with `PushedResolverReading.parse(store:)`. A reading equal to
/// the last one delivered is not delivered again.
///
/// A failed create, subscribe or read is tried again on `StoreReadSchedule`
/// (decision 0048, #304): after 1, 2, 4, 8 and 16 s, then every 30 s, until a
/// reading succeeds. A create or subscribe retry builds a new store session.
/// A failed reading is delivered at the attempts the schedule reports, so the
/// first failure drops the detected set at once and a store that stays broken
/// costs a few readings an hour. The first good reading after a failure
/// carries the count of the attempts it ended. There is no audit read: a
/// healthy session reads when the store notifies and when the host asks
/// (`requestReconcile`, on a wake or a settled path change).
///
/// Threading follows `VPNStatusMonitor`: the store dispatches on
/// `monitorQueue`, the schedule and `lastDelivered` are touched only there,
/// and `onChange` runs there. Each `start` opens a generation; a store
/// callback or a wake-up from an earlier one does nothing. A delivery and
/// `stop` pass through one `ObserverStopBarrier`, so once `stop` returns no
/// reading of the stopped generation reaches `onChange`.
package final class PushedResolverMonitor: PushedResolverObserving, @unchecked Sendable {
    /// The store calls that can fail. A test replaces one to fail it.
    package struct Calls: Sendable {
        package var create: @Sendable (CFString, SCDynamicStoreCallBack?, inout SCDynamicStoreContext) -> SCDynamicStore? = {
            SCDynamicStoreCreate(kCFAllocatorDefault, $0, $1, &$2)
        }
        package var copyMultiple: @Sendable (SCDynamicStore, CFArray) -> CFDictionary? = {
            SCDynamicStoreCopyMultiple($0, nil, $1)
        }
        package var setNotificationKeys: @Sendable (SCDynamicStore, CFArray) -> Bool = {
            SCDynamicStoreSetNotificationKeys($0, nil, $1)
        }
        package var setDispatchQueue: @Sendable (SCDynamicStore, DispatchQueue?) -> Bool = {
            SCDynamicStoreSetDispatchQueue($0, $1)
        }

        package init() {}
    }

    private let monitorQueue = DispatchQueue(label: "io.github.srps.Conduit.PushedResolverMonitor")
    private let onChangeBox = NIOLockedValueBox<(@Sendable (PushedResolverReading) -> Void)?>(nil)
    private let onEventBox = NIOLockedValueBox<(@Sendable (RuntimeEvent, LogLevel) -> Void)?>(nil)
    private let onReadBox = NIOLockedValueBox<(@Sendable (UInt64) -> Void)?>(nil)
    private let onEntryBox = NIOLockedValueBox<(@Sendable (Bool) -> Void)?>(nil)
    private let readCount = NIOLockedValueBox<UInt64>(0)
    private let lifecycleBox = NIOLockedValueBox<LifecycleState>(.init())
    private let barrier = ObserverStopBarrier()
    private let calls: Calls
    private let clock: StoreObserverClock
    /// Touched only on `monitorQueue`; reset by each generation's first attempt.
    private var schedule = StoreReadSchedule(audit: nil)
    private var lastDelivered: PushedResolverReading?
    private var lastEntry: Bool?
    /// The generation whose start block has run. Touched only on `monitorQueue`.
    private var openedGeneration: UInt64?

    private struct LifecycleState {
        var started = false
        /// Bumped by every start and stop.
        var generation: UInt64 = 0
        /// This generation's subscribed session, once one is installed.
        var store: SCDynamicStore?
        /// The one pending wake-up, and its number: a wake-up runs only while
        /// it is still the newest.
        var wake: Task<Void, Never>?
        var wakeID: UInt64 = 0
        /// A requested read is queued and has not begun: a later request of
        /// the same generation shares it, so at most one waits.
        var requestQueued = false
    }

    private static let notificationPatterns = [
        PushedResolverReading.dnsKeyPattern,
        PushedResolverReading.ipv4KeyPattern,
        PushedResolverReading.ipv6KeyPattern,
        "State:/Network/Global/DNS",
        PushedResolverReading.globalIPv4Key,
    ]

    private static let readPatterns = [
        PushedResolverReading.dnsKeyPattern,
        PushedResolverReading.ipv4KeyPattern,
        PushedResolverReading.ipv6KeyPattern,
        PushedResolverReading.globalIPv4Key,
    ]

    package init(calls: Calls = Calls(), clock: StoreObserverClock = .continuous) {
        self.calls = calls
        self.clock = clock
    }

    deinit {
        let state = lifecycleBox.withLockedValue { $0 }
        state.wake?.cancel()
        if let store = state.store { _ = calls.setDispatchQueue(store, nil) }
    }

    package func setOnChange(_ onChange: @Sendable @escaping (PushedResolverReading) -> Void) {
        onChangeBox.withLockedValue { $0 = onChange }
    }

    package func setOnEvent(_ onEvent: @Sendable @escaping (RuntimeEvent, LogLevel) -> Void) {
        onEventBox.withLockedValue { $0 = onEvent }
    }

    package var readsBegun: UInt64 { readCount.withLockedValue { $0 } }

    package func setOnRead(_ onRead: @Sendable @escaping (UInt64) -> Void) {
        onReadBox.withLockedValue { $0 = onRead }
    }

    package func setOnEntry(_ onEntry: @Sendable @escaping (Bool) -> Void) {
        onEntryBox.withLockedValue { $0 = onEntry }
    }

    package func start() {
        let generation = lifecycleBox.withLockedValue { state -> UInt64? in
            guard !state.started else { return nil }
            state.started = true
            state.generation &+= 1
            return state.generation
        }
        guard let generation else { return }
        monitorQueue.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.schedule = StoreReadSchedule(audit: nil)
            self.lastDelivered = nil
            self.lastEntry = nil
            self.openedGeneration = generation
            self.attempt(generation)
        }
    }

    package func stop() {
        let teardown = barrier.stop {
            lifecycleBox.withLockedValue { state -> (SCDynamicStore?, Task<Void, Never>?) in
                guard state.started else { return (nil, nil) }
                defer {
                    state.started = false
                    state.generation &+= 1
                    state.store = nil
                    state.wake = nil
                    state.requestQueued = false
                }
                return (state.store, state.wake)
            }
        }
        teardown.1?.cancel()
        guard let store = teardown.0 else { return }
        _ = calls.setDispatchQueue(store, nil)
    }

    /// Queues an `attempt` for the current generation, the same read a
    /// wake-up makes, unless one is already queued and not begun, which
    /// serves this request too. A request that lands before its generation's
    /// start block reads nothing: that block's own first read serves it.
    package func requestReconcile(_ reason: VPNReconcileReason) {
        let generation = lifecycleBox.withLockedValue { state -> UInt64? in
            guard state.started, !state.requestQueued else { return nil }
            state.requestQueued = true
            return state.generation
        }
        guard let generation else { return }
        monitorQueue.async { [weak self] in
            guard let self else { return }
            lifecycleBox.withLockedValue { if $0.generation == generation { $0.requestQueued = false } }
            guard openedGeneration == generation else { return }
            barrier.deliver {
                guard isCurrent(generation) else { return }
                let event = RuntimeEvent(kind: .health, event: "dns.network_reading_requested", detail: "reason=\(reason.rawValue)")
                onEventBox.withLockedValue { $0 }?(event, .info)
            }
            attempt(generation)
        }
    }

    /// One read of the live store with no subscription, for diagnostics.
    package static func readOnce() -> PushedResolverReading {
        let calls = Calls()
        var context = SCDynamicStoreContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        guard let store = calls.create("io.github.srps.Conduit.PushedResolverRead" as CFString, nil, &context) else {
            return PushedResolverReading(failure: .storeCreate)
        }
        return read(store, calls: calls).reading
    }

    private static func read(_ store: SCDynamicStore, calls: Calls) -> (reading: PushedResolverReading, entry: Bool) {
        guard let values = calls.copyMultiple(store, readPatterns as CFArray) as? [String: Any] else {
            return (PushedResolverReading(failure: .storeRead), false)
        }
        return (PushedResolverReading.parse(store: values), values[PushedResolverReading.dnsEntryKey] != nil)
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        lifecycleBox.withLockedValue { $0.started && $0.generation == generation }
    }

    /// One scheduled attempt: installs a session if this generation has none,
    /// then reads. Runs on `monitorQueue`.
    private func attempt(_ generation: UInt64) {
        guard isCurrent(generation) else { return }
        numbered(generation) {
            if let store = lifecycleBox.withLockedValue({ $0.store }) {
                read(store, generation)
                return
            }
            switch install(generation) {
            case .installed(let store): read(store, generation)
            case .failed(let failure): failed(failure, generation)
            case .superseded: return
            }
        }
    }

    /// Numbers a read before it begins and reports the number once it has ended. Runs on `monitorQueue`.
    private func numbered(_ generation: UInt64, _ read: () -> Void) {
        let number = readCount.withLockedValue { count -> UInt64 in
            count &+= 1
            return count
        }
        read()
        barrier.deliver {
            guard isCurrent(generation) else { return }
            onReadBox.withLockedValue { $0 }?(number)
        }
    }

    private enum Install {
        case installed(SCDynamicStore)
        case failed(PushedResolverReading.Failure)
        /// A stop or a restart came first; nothing was kept.
        case superseded
    }

    /// Builds a new subscribed session for `generation`. Runs on `monitorQueue`.
    private func install(_ generation: UInt64) -> Install {
        // The store retains and releases the session through its context, so
        // the session lives exactly as long as a callback can reach it.
        let session = Session(monitor: self, generation: generation)
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(session).toOpaque(),
            retain: { UnsafeRawPointer(Unmanaged<Session>.fromOpaque($0).retain().toOpaque()) },
            release: { Unmanaged<Session>.fromOpaque($0).release() },
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { store, _, info in
            guard let info else { return }
            Unmanaged<Session>.fromOpaque(info).takeUnretainedValue().storeChanged(store)
        }
        guard let store = calls.create("io.github.srps.Conduit.PushedResolverMonitor" as CFString, callback, &context) else {
            return .failed(.storeCreate)
        }
        guard calls.setNotificationKeys(store, Self.notificationPatterns as CFArray),
              calls.setDispatchQueue(store, monitorQueue) else {
            // No queue was attached, and releasing the store drops its keys.
            // The next attempt builds a new session.
            return .failed(.storeSubscribe)
        }
        let installed = lifecycleBox.withLockedValue { state -> Bool in
            guard state.started, state.generation == generation, state.store == nil else { return false }
            state.store = store
            return true
        }
        guard installed else {
            _ = calls.setDispatchQueue(store, nil)
            return .superseded
        }
        return .installed(store)
    }

    /// Runs on `monitorQueue`.
    private func read(_ store: SCDynamicStore, _ generation: UInt64) {
        guard isCurrent(generation) else { return }
        var (reading, entry) = Self.read(store, calls: calls)
        if let failure = reading.failure {
            failed(failure, generation)
            return
        }
        let healthy = schedule.succeeded(at: clock.now())
        disarm(generation)
        reading.failedAttempts = healthy.recoveredAfter ?? 0
        deliver(reading, generation)
        barrier.deliver {
            guard isCurrent(generation), entry != lastEntry else { return }
            lastEntry = entry
            onEntryBox.withLockedValue { $0 }?(entry)
        }
    }

    /// Runs on `monitorQueue`.
    private func failed(_ failure: PushedResolverReading.Failure, _ generation: UInt64) {
        let now = clock.now()
        let retry = schedule.failed(at: now)
        if retry.reports {
            deliver(PushedResolverReading(failure: failure, failedAttempts: retry.attempt), generation)
        }
        arm(after: retry.due - now, generation)
    }

    /// Replaces the pending wake-up with one `delay` seconds out.
    private func arm(after delay: TimeInterval, _ generation: UInt64) {
        let tolerance = StoreReadSchedule.leeway(for: delay)
        lifecycleBox.withLockedValue { state in
            guard state.started, state.generation == generation else { return }
            state.wake?.cancel()
            state.wakeID &+= 1
            let wakeID = state.wakeID
            state.wake = Task { [weak self, clock] in
                do {
                    try await clock.sleep(delay, tolerance)
                } catch {
                    // Cancelled: a stop, a restart, a good reading or a newer
                    // wake-up replaced this one, and owns what happens next.
                    return
                }
                guard let self else { return }
                self.monitorQueue.async { [weak self] in self?.wake(wakeID, generation) }
            }
        }
    }

    private func disarm(_ generation: UInt64) {
        let pending = lifecycleBox.withLockedValue { state -> Task<Void, Never>? in
            guard state.generation == generation else { return nil }
            defer {
                state.wake = nil
                state.wakeID &+= 1
            }
            return state.wake
        }
        pending?.cancel()
    }

    /// Runs on `monitorQueue`.
    private func wake(_ wakeID: UInt64, _ generation: UInt64) {
        guard lifecycleBox.withLockedValue({ $0.wakeID == wakeID }) else { return }
        attempt(generation)
    }

    /// Runs on `monitorQueue`. Nothing follows the callback, so a stop made
    /// inside it ends the delivery there.
    private func deliver(_ reading: PushedResolverReading, _ generation: UInt64) {
        barrier.deliver {
            guard isCurrent(generation), reading != lastDelivered else { return }
            lastDelivered = reading
            onChangeBox.withLockedValue { $0 }?(reading)
        }
    }

    /// What a store session's callback reaches: the monitor, held weakly so
    /// the store does not keep it alive, and the generation that built it.
    private final class Session {
        weak var monitor: PushedResolverMonitor?
        let generation: UInt64

        init(monitor: PushedResolverMonitor, generation: UInt64) {
            self.monitor = monitor
            self.generation = generation
        }

        /// Runs on `monitorQueue`.
        func storeChanged(_ store: SCDynamicStore) {
            guard let monitor, monitor.isCurrent(generation) else { return }
            monitor.numbered(generation) { monitor.read(store, generation) }
        }
    }
}
