// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOPosix
import RuntimeEvents

package struct ProxyOrchestratorBindings: Sendable, Codable, Equatable {
    package var proxyHost: String?
    package var proxyPort: Int?
    package var socksHost: String?
    package var socksPort: Int?
    package var localPACHost: String?
    package var localPACPort: Int?
    package var dnsHost: String?
    package var dnsPort: Int?
    /// Non-nil only while the transparent proxy is actually accepting on the
    /// intercept IP. Intercept resolver files answer with that IP, so their
    /// installation is gated on this — see `DNSManager.applyInterceptFiles`.
    package var transparentProxyHost: String?
    package var transparentProxyPort: Int?
    /// Nothing accepts at the intercept address, and the forwarder answers for the names itself (`withdrawIntercepts`).
    package var interceptsWithdrawn: Bool
    package var tunnels: [TunnelBindingInfo]

    package init(
        proxyHost: String? = nil,
        proxyPort: Int? = nil,
        socksHost: String? = nil,
        socksPort: Int? = nil,
        localPACHost: String? = nil,
        localPACPort: Int? = nil,
        dnsHost: String? = nil,
        dnsPort: Int? = nil,
        transparentProxyHost: String? = nil,
        transparentProxyPort: Int? = nil,
        interceptsWithdrawn: Bool = false,
        tunnels: [TunnelBindingInfo] = []
    ) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.socksHost = socksHost
        self.socksPort = socksPort
        self.localPACHost = localPACHost
        self.localPACPort = localPACPort
        self.dnsHost = dnsHost
        self.dnsPort = dnsPort
        self.transparentProxyHost = transparentProxyHost
        self.transparentProxyPort = transparentProxyPort
        self.interceptsWithdrawn = interceptsWithdrawn
        self.tunnels = tunnels
    }

    /// The DNS forwarder is listening *and* the transparent proxy it points
    /// clients at is accepting. Both must hold before an intercept resolver
    /// file may exist: the file promises `<domain> resolves at 127.0.0.1:<dnsPort>`
    /// and the forwarder promises that answer is a reachable listener. Either
    /// half missing turns the file into a blackhole for every client that
    /// honours it — and `/etc/resolver` outlives the process that wrote it.
    ///
    /// Read this from `ProxyOrchestrator.snapshot`, which `mutateSnapshot`
    /// updates synchronously. Do **not** read it from a UI mirror fed by
    /// `onSnapshotChange`: hosts deliver that through an async hop, so right
    /// after `startDNS()` returns the mirror still carries the snapshot taken
    /// before the transparent proxy bound — `transparentProxyPort` nil, this
    /// predicate false, and the resolver files silently withheld from a
    /// perfectly healthy stack.
    package var dnsInterceptReady: Bool { dnsPort != nil && transparentProxyPort != nil }

    /// The port an intercept resolver file names: the bound one, which a configured 0 is not (#451). It stays through a withdrawal,
    /// because only the forwarder can keep a name refused in strict mode. Without the file the system's own servers answer for it.
    package var dnsInterceptPort: Int? { transparentProxyPort != nil || interceptsWithdrawn ? dnsPort : nil }

    package var localPACURL: String? {
        guard let localPACHost, let localPACPort else { return nil }
        return "http://\(localPACHost):\(localPACPort)\(LocalPACServer.pacPath)"
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.proxyHost = try c.decodeIfPresent(String.self, forKey: .proxyHost)
        self.proxyPort = try c.decodeIfPresent(Int.self, forKey: .proxyPort)
        self.socksHost = try c.decodeIfPresent(String.self, forKey: .socksHost)
        self.socksPort = try c.decodeIfPresent(Int.self, forKey: .socksPort)
        self.localPACHost = try c.decodeIfPresent(String.self, forKey: .localPACHost)
        self.localPACPort = try c.decodeIfPresent(Int.self, forKey: .localPACPort)
        self.dnsHost = try c.decodeIfPresent(String.self, forKey: .dnsHost)
        self.dnsPort = try c.decodeIfPresent(Int.self, forKey: .dnsPort)
        self.transparentProxyHost = try c.decodeIfPresent(String.self, forKey: .transparentProxyHost)
        self.transparentProxyPort = try c.decodeIfPresent(Int.self, forKey: .transparentProxyPort)
        self.interceptsWithdrawn = try c.decodeIfPresent(Bool.self, forKey: .interceptsWithdrawn) ?? false
        self.tunnels = try c.decodeIfPresent([TunnelBindingInfo].self, forKey: .tunnels) ?? []
    }
}

package struct ProxyOrchestratorSnapshot: Sendable, Equatable, Codable {
    package var runtimeStatus: ProxyRuntimeStatus
    /// Active connections, indexed by ID. Was `[ActiveConnectionInfo]` pre-
    /// PR; the type swap eliminated the O(N) `firstIndex(where:)` scan
    /// that fired per-close and per-activity-update on the MainActor.
    /// Wire format unchanged — `ActiveConnectionStore` Codables as a bare
    /// array. See `ActiveConnectionStore`'s file-level comment for the
    /// ordering caveat (swap-remove reorders contents).
    package var activeConnections: ActiveConnectionStore
    package var upstreamStatuses: [UpstreamRuntimeStatus]
    /// Why the proxy is in a direct/degraded connectivity state (or `.none`
    /// when upstream routing is healthy). Single source of truth for direct
    /// mode health and routing predicates. Drives log severity, error-rate
    /// alarm gating, reprobe cadence, and the user-visible health summary
    /// string. See `docs/design-vpn-flap-resilience.md`.
    package var directModeCause: DirectModeCause
    /// What the VPN-state observer (Tier B utun + Tier C path-monitor fallback)
    /// believes about the VPN. Phase 3 added this field; Phase 4 wires it into
    /// the orchestrator transition table. For now it's stored verbatim — the
    /// orchestrator does not yet branch on it.
    package var vpnState: VPNObservedState
    /// The utun carrying `vpnState == .connected`, when the observer could
    /// name it. Nil in every other state and for observers that report no
    /// interface. Display only; nothing in the kernel branches on it.
    package var vpnInterfaceName: String?
    package var proxyError: String?
    package var dnsError: String?
    package var dnsRunState: ModuleRunState
    package var dnsQueryCount: Int
    package var dnsDoHFallbackCount: Int
    package var dnsCacheHitCount: Int
    package var tunnelsRunState: ModuleRunState
    package var tunnelsError: String?
    package var tunnelActiveCount: Int
    package var tunnelSessionCount: Int
    package var tunnelDNSOverrideStatus: TunnelDNSOverrideStatus
    package var bindings: ProxyOrchestratorBindings

    /// What the authenticator actually produced on the most recent handshake.
    /// Nil until the first request completes auth. Drives the UI's auth chip
    /// so "Kerberos" only appears when Kerberos really fired; a silent
    /// fallback to NTLM surfaces as `.ntlmFallback`. See `RuntimeAuthOutcome`.
    package var lastAuthOutcome: RuntimeAuthOutcome?
    /// Timestamp of the most recent auth outcome; used by the UI to age-out
    /// the chip state if auth goes quiet for a long time.
    package var lastAuthOutcomeAt: Date?
    /// Compact reason code for the last `ntlmFallback` outcome
    /// (e.g. `bad_mech`, `no_credential`, `credentials_expired`). Nil when
    /// the last outcome wasn't a fallback. Exposed so the UI and logs can
    /// distinguish "TGT missing" from "TGT expired" without round-tripping
    /// through the event stream.
    package var lastAuthFallbackReason: String?
    /// The split-DNS set the connected tunnel pushed, as Settings shows it. Set only by
    /// `ProxyOrchestrator.applyDetectedSplitDNSRules`; `.none` in a snapshot written before the field existed.
    package var detectedSplitDNS: DetectedSplitDNSDisplay
    /// The network's DNS fingerprint and the trusted-network entry it matches (decision 0058). Set only by the orchestrator's
    /// trust evaluation; `.none` in a snapshot written before the field existed.
    package var networkTrust: NetworkTrustDisplay

    package init(
        runtimeStatus: ProxyRuntimeStatus = .initial,
        activeConnections: ActiveConnectionStore = ActiveConnectionStore(),
        upstreamStatuses: [UpstreamRuntimeStatus] = [],
        directModeCause: DirectModeCause = .none,
        vpnState: VPNObservedState = .unknown,
        vpnInterfaceName: String? = nil,
        proxyError: String? = nil,
        dnsError: String? = nil,
        dnsRunState: ModuleRunState = .stopped,
        dnsQueryCount: Int = 0,
        dnsDoHFallbackCount: Int = 0,
        dnsCacheHitCount: Int = 0,
        tunnelsRunState: ModuleRunState = .stopped,
        tunnelsError: String? = nil,
        tunnelActiveCount: Int = 0,
        tunnelSessionCount: Int = 0,
        tunnelDNSOverrideStatus: TunnelDNSOverrideStatus = .notNeeded,
        bindings: ProxyOrchestratorBindings = .init(),
        lastAuthOutcome: RuntimeAuthOutcome? = nil,
        lastAuthOutcomeAt: Date? = nil,
        lastAuthFallbackReason: String? = nil,
        detectedSplitDNS: DetectedSplitDNSDisplay = .none,
        networkTrust: NetworkTrustDisplay = .none
    ) {
        self.runtimeStatus = runtimeStatus
        self.activeConnections = activeConnections
        self.upstreamStatuses = upstreamStatuses
        self.directModeCause = directModeCause
        self.vpnState = vpnState
        self.vpnInterfaceName = vpnInterfaceName
        self.proxyError = proxyError
        self.dnsError = dnsError
        self.dnsRunState = dnsRunState
        self.dnsQueryCount = dnsQueryCount
        self.dnsDoHFallbackCount = dnsDoHFallbackCount
        self.dnsCacheHitCount = dnsCacheHitCount
        self.tunnelsRunState = tunnelsRunState
        self.tunnelsError = tunnelsError
        self.tunnelActiveCount = tunnelActiveCount
        self.tunnelSessionCount = tunnelSessionCount
        self.tunnelDNSOverrideStatus = tunnelDNSOverrideStatus
        self.bindings = bindings
        self.lastAuthOutcome = lastAuthOutcome
        self.lastAuthOutcomeAt = lastAuthOutcomeAt
        self.lastAuthFallbackReason = lastAuthFallbackReason
        self.detectedSplitDNS = detectedSplitDNS
        self.networkTrust = networkTrust
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runtimeStatus = try c.decode(ProxyRuntimeStatus.self, forKey: .runtimeStatus)
        activeConnections = try c.decode(ActiveConnectionStore.self, forKey: .activeConnections)
        upstreamStatuses = try c.decode([UpstreamRuntimeStatus].self, forKey: .upstreamStatuses)
        directModeCause = try c.decode(DirectModeCause.self, forKey: .directModeCause)
        vpnState = try c.decode(VPNObservedState.self, forKey: .vpnState)
        vpnInterfaceName = try c.decodeIfPresent(String.self, forKey: .vpnInterfaceName)
        proxyError = try c.decodeIfPresent(String.self, forKey: .proxyError)
        dnsError = try c.decodeIfPresent(String.self, forKey: .dnsError)
        dnsRunState = try c.decode(ModuleRunState.self, forKey: .dnsRunState)
        dnsQueryCount = try c.decode(Int.self, forKey: .dnsQueryCount)
        dnsDoHFallbackCount = try c.decode(Int.self, forKey: .dnsDoHFallbackCount)
        dnsCacheHitCount = try c.decode(Int.self, forKey: .dnsCacheHitCount)
        tunnelsRunState = try c.decode(ModuleRunState.self, forKey: .tunnelsRunState)
        tunnelsError = try c.decodeIfPresent(String.self, forKey: .tunnelsError)
        tunnelActiveCount = try c.decode(Int.self, forKey: .tunnelActiveCount)
        tunnelSessionCount = try c.decode(Int.self, forKey: .tunnelSessionCount)
        tunnelDNSOverrideStatus = try c.decode(TunnelDNSOverrideStatus.self, forKey: .tunnelDNSOverrideStatus)
        bindings = try c.decode(ProxyOrchestratorBindings.self, forKey: .bindings)
        lastAuthOutcome = try c.decodeIfPresent(RuntimeAuthOutcome.self, forKey: .lastAuthOutcome)
        lastAuthOutcomeAt = try c.decodeIfPresent(Date.self, forKey: .lastAuthOutcomeAt)
        lastAuthFallbackReason = try c.decodeIfPresent(String.self, forKey: .lastAuthFallbackReason)
        detectedSplitDNS = try c.decodeIfPresent(DetectedSplitDNSDisplay.self, forKey: .detectedSplitDNS) ?? .none
        networkTrust = try c.decodeIfPresent(NetworkTrustDisplay.self, forKey: .networkTrust) ?? .none
    }
}

/// The host input that changed the detected split-DNS rules: the `reason` of `dns.split_table_changed`. A config
/// change is not a case, because the orchestrator's `config` setter sees it and reports `reason=config` itself.
package enum DetectedSplitDNSChangeReason: String, Hashable, Sendable {
    /// A pushed-resolver reading.
    case pushed
    /// A VPN report of `.connected`.
    case vpnConnected = "vpn_connected"
    /// A VPN report of `.unknown`, so the host pushed no rules.
    case vpnUnknown = "vpn_unknown"
    /// A VPN report of `.disconnected`.
    case vpnDisconnected = "vpn_disconnected"
    /// A VPN report of `.reasserting`.
    case flapHeld = "flap_held"
    /// The VPN observer stopped, which takes its verdict back to `.unknown`, so the host pushed no rules.
    case vpnObserverStopped = "vpn_observer_stopped"
    /// Detection stopped, so the host pushed no rules.
    case detectionOff = "detection_off"
    /// Following the pushed resolvers was turned on, so the host evaluated the observer's newest reading.
    case detectionOn = "detection_on"
    /// A reading that could not read the store, so the host pushed no rules.
    case detectionFailed = "detection_failed"
}

/// The forwarder's split-DNS state: the rules the host last pushed, and the table merged from them and the manual
/// entries. Queries read `table`; nothing merges per query.
private struct SplitDNSState: Sendable {
    var detected: [SplitDNSRule]
    var table: SplitDNSTable
}

package enum ProxyOrchestratorEvent: Sendable {
    case proxyRecovered(activeUpstream: String?)
    case proxyRecoveryFailed(summary: String, authenticationLikely: Bool)
    /// A recycle moved the running proxy listener; `snapshot.bindings` already names where it is now.
    case proxyListenerRebound
}

private final class ProxyConfigBox: @unchecked Sendable {
    private let box: NIOLockedValueBox<ProxyConfig>

    init(_ config: ProxyConfig) {
        self.box = NIOLockedValueBox(config)
    }

    var current: ProxyConfig {
        get { box.withLockedValue { $0 } }
        set { box.withLockedValue { $0 = newValue } }
    }
}

/// Reference-type holder for the authenticator factory. Exists to avoid
/// `NIOLockedValueBox<@Sendable (UpstreamProxy) throws -> ProxyAuthenticator>`,
/// whose `(inout T) throws -> R` body contract reabstracts closure-typed
/// values through @in_guaranteed/@guaranteed thunks on every invocation —
/// the box writes the re-thunked closure back to storage on body return,
/// and subsequent calls compound the thunk layers. That footgun caused a
/// ~4-frame-per-call stack-frame leak that eventually toppled the crash
/// reported on 2026-04-22 after ~550 CONNECT handshakes.
///
/// This holder reads the factory into a local via a plain class-field
/// load (no inout), releases the lock, then invokes. No inout copy-out,
/// no reabstraction cycle, no accumulation. Regression test:
/// `AuthProviderStackDepthTests.testLateBoundProviderFrameCountIsBounded`.
private final class AuthProviderHolder: @unchecked Sendable {
    private let lock = NIOLock()
    private var provider: @Sendable (UpstreamProxy) throws -> ProxyAuthenticator

    init(initial: @escaping @Sendable (UpstreamProxy) throws -> ProxyAuthenticator) {
        self.provider = initial
    }

    func set(_ newProvider: @escaping @Sendable (UpstreamProxy) throws -> ProxyAuthenticator) {
        lock.lock()
        defer { lock.unlock() }
        self.provider = newProvider
    }

    func invoke(_ upstream: UpstreamProxy) throws -> ProxyAuthenticator {
        lock.lock()
        let snapshot = self.provider
        lock.unlock()
        return try snapshot(upstream)
    }
}

@RuntimeActor
package final class ProxyOrchestrator {
    package var onSnapshotChange: ((ProxyOrchestratorSnapshot) -> Void)? {
        // Fire the initial snapshot synchronously when the consumer wires
        // up the callback — that's the AppState bootstrap that builds the
        // first UI render. Goes through the immediate path so any pending
        // coalesced flush is cancelled (otherwise we'd double-emit).
        didSet { emitSnapshotImmediate() }
    }
    package var onEvent: ((ProxyOrchestratorEvent) -> Void)?

    package let logStore: any LogSink
    /// Injected so a composition can give its diagnostic writers the same log before
    /// the orchestrator exists (#222). Defaults to a private log.
    package let eventLog: RuntimeEventLog
    /// Rate-limits `auth.kerberos_fallback_ntlm` and its log line per host
    /// and reason: every handshake through a proxy Kerberos cannot ticket
    /// falls back, and one line each flooded `proxy.log` and the bounded
    /// `eventLog` (#99).
    private let authFallbackEventGate: RuntimeEventRepeatGate
    /// Connection audit log sink. Defaults to
    /// `DiscardingConnectionAuditSink` (silent) so the orchestrator can
    /// be constructed without one in headless / test contexts. The
    /// SwiftUI app and `pm-proxy` (when audit is enabled in config) wire
    /// in `FileConnectionAuditSink` pointed at `$state-dir/audit.ndjson`.
    package let auditSink: any ConnectionAuditSink
    package private(set) var snapshot = ProxyOrchestratorSnapshot()

    /// Read-only snapshot accessor for the live config, callable from any
    /// thread / any actor isolation. Allocated once at `init`; callers
    /// (`AppState`, `pm-proxy`) capture it at startup and forward to the
    /// `credentialBasedAuthenticatorProvider` factory closure that runs on
    /// NIO event loops.
    ///
    /// Previously `AppState` and `pm-proxy` each maintained
    /// their own `NIOLockedValueBox<ProxyConfig>` mirror to satisfy the
    /// auth factory's `@Sendable () -> ProxyConfig` requirement. With this
    /// stored property, the orchestrator becomes the single source of
    /// truth and the mirrors collapse.
    ///
    /// **Invariant**: the `config` setter must update `configBox` *before*
    /// running side-effects so the closure never returns a snapshot older
    /// than the in-flight reload. This ordering is load-bearing for the
    /// auth factory; do not reorder.
    package let configSnapshotProvider: @Sendable () -> ProxyConfig

    private func mutateSnapshot(_ body: (inout ProxyOrchestratorSnapshot) -> Void) {
        body(&snapshot)
        emitSnapshotImmediate()
    }

    // MARK: - Snapshot emission throttle (PR 5 of perf cleanup)
    //
    // Two-tier emission:
    //
    //   - State-transition callsites (start/stop, vpn changes, errors,
    //     direct-mode flips, auth outcome, the `mutateSnapshot` helper)
    //     call `emitSnapshotImmediate()`. The UI sees these instantly.
    //
    //   - Counter-tier callsites (per-connection open/close, per-request
    //     completion, DNS metric tick, tunnel session count) call
    //     `emitSnapshotCoalesced()`. Multiple coalesced calls within
    //     `snapshotCoalesceInterval` collapse to one emission at the end
    //     of the window.
    //
    // Why: the per-request callbacks fire synchronously on every wire-level
    // event. At 50 req/s burst that meant 150 MainActor `onSnapshotChange`
    // fan-outs per second through the `RuntimePresentationAdapter`. The
    // adapter then re-coalesces *publishes* at 1 Hz, so the immediate
    // fan-out gave the UI nothing actionable — the immediate-tier fields
    // (state, vpn, errors, bindings, auth outcome) only change on rare
    // events anyway, and counter-tier fields are coalesced again at the
    // adapter boundary. Throttling the orchestrator emission caps the
    // upstream work at 10 Hz without changing what the UI shows.
    //
    // 100ms is fast enough that no human notices the lag on counter
    // increments (the adapter then re-coalesces at 1 Hz before publishing).
    // Slow enough that a 100 req/s burst translates to ≤ 10 emissions/s
    // instead of 300+.
    //
    // State-transition emissions cancel any pending coalesced flush — the
    // immediate emission already carried the snapshot, so re-emitting the
    // same snapshot 99ms later would be redundant.
    //
    // See `SnapshotCoalescingTests` for the locked-down behaviour.

    /// Maximum coalesce window for counter-tier emissions. 100ms.
    private static let snapshotCoalesceInterval: DispatchTimeInterval = .milliseconds(100)

    /// `true` when a counter-tier callsite has mutated the snapshot but
    /// the throttled flush hasn't fired yet. Cleared by every emission
    /// path (`flushPendingSnapshot()` or the cancellation in
    /// `emitSnapshotImmediate()`).
    private var snapshotCoalescePending = false

    /// Active timer awaiting the next coalesced flush. Owned here so
    /// `emitSnapshotImmediate()` can cancel a pending flush. The timer
    /// captures `[weak self]`, so one that fires after a teardown is safe.
    private var snapshotCoalesceTimer: DispatchSourceTimer?
    /// Advanced by every arm and cancel of `snapshotCoalesceTimer`. The timer fires on a global queue and hops to the owner, so a hop
    /// can arrive after its timer was cancelled or replaced; it flushes only under the generation it was armed with.
    private var snapshotCoalesceGeneration: UInt64 = 0

    /// State-transition emit. Bypasses the throttle, cancels any pending
    /// coalesced flush, and fires `onSnapshotChange` synchronously.
    /// Use from `mutateSnapshot`, lifecycle paths, vpn transitions, etc.
    private func emitSnapshotImmediate() {
        if snapshotCoalescePending || snapshotCoalesceTimer != nil {
            snapshotCoalescePending = false
            snapshotCoalesceTimer?.cancel()
            snapshotCoalesceTimer = nil
            snapshotCoalesceGeneration &+= 1
        }
        onSnapshotChange?(snapshot)
    }

    /// Counter-tier emit. Marks snapshot dirty and schedules a flush at
    /// most once per `snapshotCoalesceInterval`. Subsequent calls within
    /// the window are absorbed (no extra timer, no extra emission).
    private func emitSnapshotCoalesced() {
        snapshotCoalescePending = true
        guard snapshotCoalesceTimer == nil else { return }
        snapshotCoalesceGeneration &+= 1
        let generation = snapshotCoalesceGeneration
        // One-shot, so it hops once. Sendable, so it assumes no actor on the queue it fires on.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + Self.snapshotCoalesceInterval)
        timer.setEventHandler { @Sendable [weak self] in
            Task { @RuntimeActor [weak self] in
                self?.flushPendingSnapshot(armedAs: generation)
            }
        }
        timer.resume()
        snapshotCoalesceTimer = timer
    }

    /// Timer handler. Drops the timer reference, then emits if a coalesced
    /// flush is still pending (a state-transition emit might have already
    /// flushed and cancelled in the gap between schedule and fire — in
    /// which case `snapshotCoalescePending` is false and we no-op). A hop
    /// from a timer that was cancelled or replaced since does nothing.
    private func flushPendingSnapshot(armedAs generation: UInt64) {
        guard generation == snapshotCoalesceGeneration else { return }
        snapshotCoalesceTimer = nil
        snapshotCoalesceGeneration &+= 1
        guard snapshotCoalescePending else { return }
        snapshotCoalescePending = false
        onSnapshotChange?(snapshot)
    }

    /// Test seam — drives the same `emitSnapshotCoalesced` path the
    /// per-connection / per-request callbacks use. Production callers
    /// reach this through `onConnectionOpened` etc.; `SnapshotCoalescingTests`
    /// drives it directly so the throttle is testable without standing up
    /// real client connections.
    package func triggerCoalescedSnapshotEmitForTesting() {
        emitSnapshotCoalesced()
    }

    /// Test seam — runs `body` against the snapshot and emits via the
    /// immediate path (the same one `mutateSnapshot` uses internally).
    /// Lets `SnapshotCoalescingTests` verify the immediate-cancels-pending
    /// contract without leaking the private `mutateSnapshot` helper.
    package func mutateSnapshotForTesting(_ body: (inout ProxyOrchestratorSnapshot) -> Void) {
        mutateSnapshot(body)
    }

    /// Test seam — exercises direct-mode side effects without depending on
    /// live upstream reachability. Browser PAC policy follows config only.
    package func setDirectModeForTesting(_ cause: DirectModeCause) {
        setDirectMode(cause)
    }

    private func emitEvent(_ kind: RuntimeEventKind, _ event: String, detail: String? = nil) {
        eventLog.append(RuntimeEvent(kind: kind, event: event, detail: detail))
    }

    /// Records an admitted ladder's outcome (`proxy_recovery.*`), then logs the line derived from it. Called at the two sites where the
    /// outcome decides the state, before the state changes or the callback runs.
    private func emitRecoveryOutcome(_ outcome: ProxyRecoveryEvent) {
        let event = RuntimeEvent(payload: .proxyRecovery(outcome))
        eventLog.append(event)
        let level: LogLevel = switch outcome {
        case .recovered: .notice
        case .failed: .warning
        }
        logStore.log(level, "Recovery ladder outcome: \(event.event) \(event.detail ?? "")", category: .network)
    }

    private func localPACScriptConfig() -> ProxyConfig {
        var scriptConfig = config
        let actualProxyHost = localProxyServer.listeningHost ?? scriptConfig.effectiveClientHost
        scriptConfig.localHost = Self.loopbackReachableProxyHost(actualProxyHost)
        if let actualProxyPort = localProxyServer.listeningPort {
            scriptConfig.localPort = actualProxyPort
        }
        return scriptConfig
    }

    private func localPACScript() -> String {
        // Browsers retain PAC contexts independently of HTTP cache headers.
        // Keep VPN decisions inside Conduit: a cached off-VPN DIRECT script
        // must never strand new browser requests after the VPN reconnects.
        PACScriptEmitter.script(for: localPACScriptConfig(), directRoutingAllowed: config.enabledUpstreams.isEmpty)
    }

    private static func loopbackReachableProxyHost(_ host: String) -> String {
        switch host {
        case "0.0.0.0", "::", "[::]":
            return "127.0.0.1"
        default:
            return host
        }
    }

    /// Reconciles the PAC listener for `epoch`, the lifecycle admission it runs under. It runs inside a bind step, so nothing else binds
    /// while it works. Each suspension is followed by an epoch check, so a stop or newer start that arrived meanwhile publishes nothing here.
    private func reconcileLocalPACServer(reason: String, epoch: Int) async throws {
        let currentConfig = config
        guard currentConfig.localPACEnabled else {
            if localPACServer.isRunning {
                emitEvent(.routing, "local_pac.stopping", detail: "reason=\(reason)")
                await localPACServer.stop()
                try ensureStartCurrent(epoch)
                emitEvent(.routing, "local_pac.stopped", detail: "reason=\(reason)")
                mutateSnapshot {
                    $0.bindings.localPACHost = nil
                    $0.bindings.localPACPort = nil
                }
            }
            return
        }

        let script = localPACScript()
        if localPACServer.isRunning, localPACServer.listeningPort == currentConfig.localPACPort || currentConfig.localPACPort == 0 {
            localPACServer.updateScript(script)
            emitEvent(.routing, "local_pac.updated", detail: "reason=\(reason)")
        } else {
            if localPACServer.isRunning {
                emitEvent(.routing, "local_pac.restarting", detail: "reason=\(reason)")
                await localPACServer.stop()
                try ensureStartCurrent(epoch)
            } else {
                emitEvent(.routing, "local_pac.starting", detail: "reason=\(reason)")
            }
            do {
                try await localPACServer.start(
                    host: Self.localPACListenHost,
                    port: currentConfig.localPACPort,
                    script: script
                )
                emitEvent(.routing, "local_pac.started", detail: "reason=\(reason)")
            } catch {
                emitEvent(.routing, "local_pac.failed", detail: error.localizedDescription)
                throw error
            }
        }

        // A bind that finished after a stop was admitted still published. That stop's teardown waits for this effect and then closes it,
        // unless a newer start overtook the stop first, in which case that start reuses or restarts the listener.
        try ensureStartCurrent(epoch)
        mutateSnapshot {
            $0.bindings.localPACHost = self.localPACServer.listeningHost
            $0.bindings.localPACPort = self.localPACServer.listeningPort
        }
    }

    /// Reporter for runtime auth outcomes. Called from the NIO-spawned
    /// auth `Task` (off the owner) via the `outcomeHandler` closure
    /// threaded through `credentialBasedAuthenticatorProvider`. Emits the
    /// `.auth` event first (per AGENTS.md "events-first" invariant),
    /// derives the human-readable log line from the same decision, and
    /// schedules an owner hop to mutate the snapshot so the UI chip
    /// reflects runtime reality rather than configured intent.
    ///
    /// `nonisolated` because the call site is an NIO Task; we do the hop
    /// internally rather than forcing every caller to wrap in `Task { @RuntimeActor in }`.
    package nonisolated func reportAuthOutcome(
        _ outcome: RuntimeAuthOutcome,
        host: String,
        reason: String? = nil,
        diagnostics: String? = nil
    ) {
        var fallbackLine: String?
        switch outcome {
        case .kerberos:
            eventLog.append(RuntimeEvent(kind: .auth, event: "auth.kerberos_succeeded", detail: "host=\(host)"))
        case .ntlmFallback:
            fallbackLine = reportKerberosFallback(host: host, reason: reason, diagnostics: diagnostics)
        case .ntlmDirect:
            eventLog.append(RuntimeEvent(kind: .auth, event: "auth.ntlm_configured", detail: "host=\(host)"))
        }

        // Log line is derived from the event. `.notice` across all
        // transitions so the Logs view (buffered threshold defaults to
        // `.notice`) picks them up. Transition-gating on `prior` keeps the
        // `.kerberos` / `.ntlmDirect` cases to one line per state change;
        // `.ntlmFallback` logs whenever its event was emitted: once per
        // host and reason per minute (#99). The snapshot follows every
        // outcome, reported or not, so the UI chip stays current.
        Task { @RuntimeActor [weak self] in
            guard let self else { return }
            // The proxy listeners and the proxied tunnels both authenticate through the late-bound provider, so either one admitted
            // running is a producer whose outcome is the chip's. A hop that lands once neither admits running publishes nothing, and logs no
            // transition the chip will not show: the proxy's stop cleared the outcome, and the next run reports its own. Before either
            // admitted anything, nothing has cleared it.
            let publishes = self.proxyLifecycle.admitsRunning || self.tunnelLifecycle.admitsRunning
                || (self.proxyLifecycle.epoch == 0 && self.tunnelLifecycle.epoch == 0)
            let prior = self.snapshot.lastAuthOutcome
            switch outcome {
            case .ntlmFallback:
                if let fallbackLine {
                    self.logStore.log(.notice, fallbackLine, category: .auth)
                }
            case .kerberos where publishes && prior != .kerberos:
                self.logStore.log(.notice, "Using Kerberos for \(host).", category: .auth)
            case .ntlmDirect where publishes && prior != .ntlmDirect:
                self.logStore.log(.notice, "Using NTLMv2 (configured) for \(host).", category: .auth)
            default:
                break
            }
            guard publishes else { return }
            self.mutateSnapshot { snap in
                snap.lastAuthOutcome = outcome
                snap.lastAuthOutcomeAt = Date()
                snap.lastAuthFallbackReason = (outcome == .ntlmFallback) ? reason : nil
            }
        }
    }

    /// Emits `auth.kerberos_fallback_ntlm` unless `authFallbackEventGate`
    /// holds it back, and returns the log line derived from it, or `nil`
    /// when held back. `suppressed=` counts the fallbacks for this host and
    /// reason held back since the previous event.
    private nonisolated func reportKerberosFallback(host: String, reason: String?, diagnostics: String?) -> String? {
        guard let suppressed = authFallbackEventGate.admit(host: host, reason: reason ?? "") else {
            return nil
        }
        var detail = "host=\(host)"
        if let reason { detail += " reason=\(reason)" }
        if let diagnostics { detail += " \(diagnostics)" }
        detail += " suppressed=\(suppressed)"
        eventLog.append(RuntimeEvent(kind: .auth, event: "auth.kerberos_fallback_ntlm", detail: detail))

        let cause = [reason, diagnostics].compactMap { $0 }.joined(separator: ", ")
        var line = "Kerberos unavailable for \(host)\(cause.isEmpty ? "" : " (\(cause))"); falling back to NTLMv2."
        if suppressed > 0 {
            line += " \(suppressed) fallbacks for this host and reason were not logged since the last line."
        }
        return line
    }

    package var config: ProxyConfig {
        get { configBox.current }
        set {
            // `configBox` first, as `configSnapshotProvider` requires. Every config write passes here, direct ones
            // included, so the forwarder's table never keeps entries the config no longer has.
            configBox.current = newValue
            swapSplitDNSTable(reason: "config")
            networkTrustCoordinator.apply(user: newValue.dns.trustedNetworks, dismissed: newValue.dns.dismissedNetworks)
        }
    }

    /// The detected half of the forwarder's split-DNS table from now on. The merged table is
    /// `SplitDNSTable(manual: config.dnsEntries, detected: rules)`; a change swaps it and emits
    /// `dns.split_table_changed`. Never restarts the forwarder, and is safe before it has started.
    package func applyDetectedSplitDNSRules(
        _ rules: [SplitDNSRule], display: DetectedSplitDNSDisplay, reason: DetectedSplitDNSChangeReason
    ) {
        swapSplitDNSTable(detected: rules, reason: reason.rawValue)
        if snapshot.detectedSplitDNS != display {
            mutateSnapshot { $0.detectedSplitDNS = display }
        }
    }

    package var detectedSplitDNSRules: [SplitDNSRule] {
        splitDNSBox.withLockedValue { $0.detected }
    }

    /// The network the Mac is on, from the primary service's `State:` DNS key (decisions 0050 and 0058). Never restarts
    /// the forwarder; safe before it has started. The host validates it. Returns whether it changed.
    @discardableResult
    package func applyNetworkFingerprint(_ network: NetworkFingerprint) -> Bool {
        networkTrustCoordinator.apply(network: network)
    }

    /// What a configuration profile says about trusted networks, validated by the host. Returns whether it changed.
    @discardableResult
    package func applyManagedTrustedNetworks(_ managed: ManagedTrustedNetworks) -> Bool {
        networkTrustCoordinator.apply(managed: managed)
    }

    /// Cisco Secure Client's trusted-network entries (decision 0058 item 10), validated by the host. Returns whether they changed.
    @discardableResult
    package func applyImportedTrustedNetworks(_ imported: ImportedTrustedNetworks) -> Bool {
        networkTrustCoordinator.apply(imported: imported)
    }

    /// Decision 0061: the host asked for a reading of the network's DNS after a wake or a path change; until it lands
    /// (`restoreNetworkTrust`) the trusted-network match is not used.
    package func withholdNetworkTrust(_ reason: VPNReconcileReason) {
        networkTrustCoordinator.withhold(reason: reason)
    }

    /// A reading taken after the last `withholdNetworkTrust` has been applied.
    package func restoreNetworkTrust() {
        networkTrustCoordinator.restore()
    }

    package var networkTrustHold: NetworkTrustHold { networkTrustCoordinator.hold }

    package var networkResolverServers: [String] {
        networkTrustCoordinator.state.network.servers
    }

    package var networkTrust: NetworkTrustState {
        networkTrustCoordinator.state
    }

    private func publishNetworkTrust(_ display: NetworkTrustDisplay) {
        if snapshot.networkTrust != display {
            mutateSnapshot { $0.networkTrust = display }
        }
    }

    func handleDNSResolutionRecovered(_ recovery: DNSResolutionRecovery) async {
        let pac = pacRoutingEngine != nil && config.pacRoutingEnabled && !config.pacURL.isEmpty
        let reprobe = isProxyActive && snapshot.directModeCause.usesDirectReprobeTimer
        let detail = "unanswered=\(recovery.unansweredBefore) via=\(recovery.viaNetworkResolver ? "network_resolver" : "upstream") "
            + "pac=\(pac ? "refresh" : "off") reprobe=\(reprobe ? "started" : "not_direct")"
        emitEvent(.health, "dns.resolution_recovered", detail: detail)
        logStore.log(.notice, "DNS is answering on this path again; retrying what failed meanwhile: \(detail)", category: .network)
        if pac {
            await refreshPACRouting(force: true, honorBackoff: false)
        }
        if reprobe {
            directModeReprobeTick(armedAs: directModeReprobeGeneration)
        }
    }

    /// Rebuilds the merged table from the current config and `detected`, or the stored rules when nil.
    private func swapSplitDNSTable(detected: [SplitDNSRule]? = nil, reason: String) {
        let manual = configBox.current.dnsEntries
        let swapped = splitDNSBox.withLockedValue { state -> SplitDNSTable? in
            if let detected { state.detected = detected }
            let table = SplitDNSTable(manual: manual, detected: state.detected)
            guard table != state.table else { return nil }
            state.table = table
            return table
        }
        guard let table = swapped else { return }
        let detectedDomains = table.rules.count { $0.origins.contains { $0 != .manual } }
        let manualDomains = SplitDNSTable.manualDomainCount(in: manual)
        let detail = "detected_domains=\(detectedDomains) manual_domains=\(manualDomains) rules=\(table.rules.count) reason=\(reason)"
        emitEvent(.health, "dns.split_table_changed", detail: detail)
        logStore.log(.notice, "Split-DNS table changed: \(detail)", category: .network)
    }

    /// Whether the proxy listener is in a state that can meaningfully service
    /// reconfiguration side-effects (restart, connectivity re-probe, health-loop restart).
    /// Re-evaluated from `snapshot.runtimeStatus.state` on every read so that callers
    /// spanning `stopProxy()` / `startProxy()` cannot observe a stale snapshot — the
    /// earlier pattern of capturing this value once at the top of `applyConfigChange`
    /// allowed the upstream-refresh branch to run against a `.failed` / `.stopped`
    /// proxy when an intervening restart threw.
    private var isProxyActive: Bool {
        switch snapshot.runtimeStatus.state {
        case .running, .degraded, .recovering:
            return true
        case .stopped, .starting, .failed:
            return false
        }
    }

    /// Apply a new config with targeted subsystem reconfiguration.
    /// Only restarts subsystems whose config sections actually changed.
    ///
    /// Every taken decision branch emits a structured `RuntimeEvent` *before* the human-readable
    /// log line, per the AGENTS.md "events first, logs derived" contract — the event stream is
    /// the contract with the UI, `pmctl`, and `pm-sim`; log lines are for tailing humans.
    ///
    /// `explicitOld` exists for the GUI app: its `$config` Combine sink mirrors
    /// every keystroke straight into `self.config`, so by the time the settings
    /// sheet saves, `config == newConfig` and an internally-derived diff would
    /// always be empty (the historical "edits only apply after restart" bug).
    /// The app passes its last-reconciled snapshot instead. Headless callers
    /// (daemon) omit it and get the previous behavior.
    package func applyConfigChange(_ newConfig: ProxyConfig, from explicitOld: ProxyConfig? = nil) async {
        // Reject the whole edit before publishing any part of it. Two rows
        // cannot own one listener or one health result (#435).
        if let conflict = TunnelDefinition.identityConflict(in: newConfig.tunnelDefinitions) {
            rejectTunnelReload([conflict])
            return
        }
        let oldConfig = explicitOld ?? config
        let diff = ConfigDiff(old: oldConfig, new: newConfig)
        guard diff.hasChanges else {
            guard diff.inputChanged else { return }
            emitEvent(.config, "config.metadata_changed")
            config = newConfig
            return
        }

        config = newConfig

        if diff.loggingChanged {
            emitEvent(.config, "config.logging_changed")
            logStore.log(.notice, "Config reload: logging updated.", category: .general)
        }

        // Live, like the listener branches below: a stop in flight has already ended the loop, and the next start runs it with the new
        // interval.
        if diff.healthChanged && isProxyLive {
            emitEvent(.config, "config.health_restart")
            healthChecker.stop()
            startHealthLoop()
            logStore.log(.notice, "Config reload: health check interval updated.", category: .general)
        }

        if diff.routingChanged {
            emitEvent(.config, "config.routing_changed")
            await refreshPACRouting(force: true)
            logStore.log(.notice, "Config reload: routing rules applied (no restart).", category: .general)
        }

        if diff.pacRouteLimitChanged {
            // Read by the PAC engine on every answer; nothing to refresh.
            let detail = "limit=\(newConfig.pacUsableRouteLimit)"
            emitEvent(.config, "config.pac_route_limit_changed", detail: detail)
            logStore.log(.notice, "Config reload: PAC route limit updated (\(detail)).", category: .pac)
        }

        if diff.dnsFirstAfterWakeChanged {
            // Read by the forwarder on every public lookup (decision 0058 item 12); nothing to restart.
            let detail = "enabled=\(newConfig.dns.trustedNetworkDNSFirstAfterWake)"
            emitEvent(.config, "config.dns_first_after_wake_changed", detail: detail)
            logStore.log(.notice, "Config reload: trusted network DNS first after wake updated (\(detail)).", category: .network)
        }

        // The forwarder binds `ProxyConfig.dnsForwarderHost`, not the proxy's
        // listen host, so only a DNS section edit restarts it.
        // A stop in flight still reads running until its teardown ends; a restart admitted then would bind after it. The restart's epoch
        // is the one this check found running, taken in the same turn.
        if diff.dnsChanged && snapshot.dnsRunState == .running && dnsLifecycle.admitsRunning {
            let epoch = dnsLifecycle.epoch
            emitEvent(.config, "config.dns_restart", detail: "reason=dns_section")
            logStore.log(.notice, "Config reload: DNS config changed, restarting DNS forwarder.", category: .network)
            // The rebind is a start too: a start that finds it in flight joins its completion rather than reading `starting` as done.
            await awaitInfallibleStart(category: .network) {
                try await self.dnsLifecycle.runStart(epoch: epoch) { await self.restartDNS(epoch: epoch) }
            }
        }

        if diff.tunnelsChanged && (snapshot.tunnelsRunState == .running || snapshot.tunnelsRunState == .warning)
            && tunnelLifecycle.admitsRunning {
            emitEvent(.config, "config.tunnels_reconcile")
            logStore.log(.notice, "Config reload: tunnel definitions changed, reconciling.", category: .tunnel)
            await reconcileTunnels()
        }

        // Auth section: invalidate pooled credentials so the next request rebuilds the
        // SPNEGO/NTLM handshake against the new mode/username/domain. Without this the
        // pool would cheerfully reuse already-authed connections that were established
        // under the old auth config until they aged out, silently masking the change.
        if diff.authChanged {
            let modeChanged = oldConfig.auth.mode != newConfig.auth.mode
            let detail = modeChanged
                ? "mode \(oldConfig.auth.mode.rawValue) → \(newConfig.auth.mode.rawValue)"
                : "credentials updated"
            emitEvent(.auth, "config.auth_changed", detail: detail)
            // Clear runtime auth outcome so the UI chip stops asserting the
            // previous mode's result against the new configuration. Without
            // this, switching from `systemNegotiated` (last outcome=
            // `.kerberos`) to `ntlmv2` would leave the chip reading
            // "Kerberos" until the first new-config handshake fires —
            // contradicting `OverviewView.authBadge`'s "runtime over configured"
            // contract. Done unconditionally (regardless of `isProxyActive`)
            // because the snapshot is the source of truth even between
            // proxy run cycles. Mirrors the `stopProxy()` reset of these
            // same fields below for the same reason.
            mutateSnapshot {
                $0.lastAuthOutcome = nil
                $0.lastAuthOutcomeAt = nil
                $0.lastAuthFallbackReason = nil
            }
            if isProxyActive {
                // `reauthenticate()` is `throws` to satisfy `RecoverableProxyService` (the
                // auto-recovery escalation contract) even though the current pool-flush body
                // never throws. Surface a structured event + warning if it ever does, rather
                // than swallowing it with `try?` — per the AGENTS.md "no silent failures" rule.
                do {
                    try await localProxyServer.reauthenticate()
                    tunnelConnectionPool.resetAuthentication()
                    emitEvent(.auth, "config.tunnel_auth_reauth", detail: detail)
                    logStore.log(.notice, "Config reload: auth updated (\(detail)); pooled proxy/tunnel connections will re-authenticate on next request.", category: .auth)
                } catch {
                    emitEvent(.auth, "config.auth_reauth_failed", detail: error.localizedDescription)
                    logStore.log(
                        .warning,
                        "Config reload: pool re-authentication failed — \(error.localizedDescription). Pooled connections may continue to use the old auth mode until they age out.",
                        category: .auth
                    )
                }
            } else {
                logStore.log(.notice, "Config reload: auth updated (\(detail)); proxy not active, change will apply on next start.", category: .auth)
            }
        }

        // Live, not merely active: a stop in flight still reads active until its teardown ends, and a restart admitted then would start
        // the proxy again after that stop. The next start binds the new listener config instead.
        if diff.proxyChanged && isProxyLive {
            if diff.proxyListenerChanged {
                emitEvent(.config, "config.proxy_restart")
                logStore.log(.notice, "Config reload: proxy listener config changed, restarting proxy (preserving in-flight tunnels).", category: .proxy)
                // Preserve dedicated CONNECT tunnels across the listener swap. The
                // user changed listener config (host/port/SOCKS), not their intent
                // to keep current HTTPS streams alive — those tunnels are byte-relays
                // tied to channels held by client/upstream pipelines, independent of
                // the new listener identity. See docs/design-vpn-flap-resilience.md.
                // The stop takes the next epoch before it suspends. A start or stop admitted during its teardown owns the listeners after
                // it, so the restart starts only while that epoch is still the latest.
                let restartEpoch = lifecycleEpoch + 1
                await stopProxy(scope: .allButDedicated)
                do {
                    try ensureStartCurrent(restartEpoch)
                    try await startProxy()
                } catch is CancellationError {
                    // The epoch checks throw this alone: a start or stop admitted during the restart owns the listener now. Not a failure.
                    emitEvent(.config, "config.proxy_restart_superseded", detail: "reason=lifecycle")
                    logStore.log(.info, "Config reload: proxy restart superseded by a start or stop.", category: .proxy)
                } catch {
                    // startProxy() already logs the underlying error and marks the snapshot as
                    // .failed with proxyError, but the restart context is lost at that call site.
                    // Emit a dedicated event + warning so the reload path surfaces the failure
                    // both to event subscribers and to anyone tailing logs during a SIGHUP /
                    // config reload.
                    emitEvent(.config, "config.proxy_restart_failed", detail: error.localizedDescription)
                    logStore.log(
                        .warning,
                        "Config reload: proxy restart failed — \(error.localizedDescription). Listener is now stopped; check proxyError in status.",
                        category: .proxy
                    )
                }
            } else {
                emitEvent(.config, "config.proxy_limits_updated")
                logStore.log(.notice, "Config reload: proxy limits updated (no restart).", category: .proxy)
            }
        }

        // Re-checked via `isProxyLive` rather than a captured flag: a failed restart
        // above will have put the proxy in `.failed` / `.stopped`, and a stop in flight
        // still reads active until its teardown ends. Probing then would publish over the
        // snapshot that stop clears. The probe runs under this reload's lifecycle, so a
        // start or stop admitted while it is out drops its result.
        if diff.upstreamsChanged && isProxyLive {
            emitEvent(.config, "config.upstreams_refresh")
            if await refreshConnectivityMode(lifecycle: lifecycleEpoch) != nil {
                refreshUpstreamStatuses()
            }
            logStore.log(.notice, "Config reload: upstream list updated.", category: .proxy)
        } else if diff.upstreamsChanged {
            let state = snapshot.runtimeStatus.state.rawValue + (isStopInFlight ? " stop_in_flight=true" : "")
            emitEvent(.config, "config.upstreams_deferred", detail: "state=\(state)")
            logStore.log(
                .notice,
                "Config reload: upstream list changed, but proxy is not active (state=\(state)) — deferring connectivity refresh until next start.",
                category: .proxy
            )
        }

        // One reconciliation point for all browser PAC dependencies. Listener
        // replacement already rebuilt the endpoint with its actual bound port.
        // A stopped/failed host defers policy installation to the next start, and so does one with a stop in flight: a refresh admitted
        // then would take that stop's epoch, wait behind its teardown and bind the PAC listener after it.
        if diff.localPACChanged, !diff.proxyListenerChanged, isProxyLive {
            let event = oldConfig.proxy.strictMode != newConfig.proxy.strictMode && newConfig.localPACEnabled
                ? "config.strict_mode_pac_refresh" : "config.local_pac_refresh"
            emitEvent(.config, event, detail: "reason=config_reload")
            do {
                // The PAC restart is a listener step like a start's, so it waits behind any teardown in flight and is superseded by a
                // lifecycle operation admitted after this reload began.
                let epoch = lifecycleEpoch
                try await runPhysicalEffect(epoch: epoch) {
                    try self.ensureStartCurrent(epoch)
                    try await self.reconcileLocalPACServer(reason: "config_reload", epoch: epoch)
                }
            } catch is CancellationError {
                // The epoch checks throw this alone: a start or stop admitted during the refresh owns the PAC listener now. Not a failure.
                emitEvent(.config, "config.local_pac_refresh_superseded", detail: "reason=lifecycle")
                logStore.log(.info, "Config reload: local PAC update superseded by a start or stop.", category: .pac)
            } catch {
                // A bind failure, which `reconcileLocalPACServer` reported as local_pac.failed before it threw.
                logStore.log(.warning, "Config reload: local PAC update failed — \(error.displayDescription).", category: .pac)
            }
        }
    }

    package func testUpstream(_ upstream: UpstreamProxy) async -> ProbeResult? {
        var upstream = upstream
        upstream.enabled = true
        let prober = UpstreamProber(
            group: MultiThreadedEventLoopGroup.singleton, logger: logStore, proxyAddresses: proxyAddresses
        )
        guard let result = await prober.probeAll([upstream]).first else {
            emitEvent(.health, "upstream.test.probe_empty", detail: "name=\(upstream.name)")
            return nil
        }
        emitEvent(
            .health,
            "upstream.test",
            detail: "name=\(result.proxy.name) reachable=\(result.reachable) latencyMS=\(result.latencyMS)"
        )
        return result
    }

    private let configBox: ProxyConfigBox
    /// Factory for upstream-proxy authenticators. Injected by callers that link
    /// the `ProxyAuth` target (which owns the concrete NTLM / Negotiate impls);
    /// the kernel no longer references those types directly.
    ///
    /// When the caller does not provide one (most tests, `pm-sim`), we install
    /// a closure that throws `ProxyAuthenticatorNotConfiguredError` on first
    /// use — tests that never trip a 407 are unaffected.
    ///
    /// The factory lives at the caller rather than inside the orchestrator.
    /// Backing storage for the authenticator factory closure. Held in a
    /// small reference-typed holder (class + `NIOLock`) so writes via
    /// `setAuthenticatorProvider` are visible to every closure that
    /// captured the holder — mirrors the `configBox` pattern three
    /// declarations above. Callers do not read this property directly;
    /// they go through `lateBoundAuthenticatorProvider` below (or,
    /// equivalently, through the lazy-var-captured closures that
    /// consume it).
    ///
    /// **Why not `NIOLockedValueBox<@Sendable (String) -> ...>`?** The
    /// box's `(inout T) -> R` contract reabstracts the stored closure
    /// through `@in_guaranteed`/`@guaranteed` thunks on every body
    /// invocation and writes the re-thunked value back into the box.
    /// Each `lateBoundAuthenticatorProvider(host)` call therefore
    /// layered another `~4` stack frames onto the next call's stored
    /// factory — 500 CONNECT handshakes → 2000-frame stack overflow,
    /// observed as the `thunk for @escaping @Sendable (String) ->
    /// ProxyAuthenticator` recursion in the 2026-04-22 crash report.
    /// `AuthProviderHolder` below reads the factory into a local
    /// via simple class-field load (no inout), so there is no write-
    /// back and no thunk accumulation. See
    /// `AuthProviderStackDepthTests.testLateBoundProviderFrameCountIsBounded`
    /// for the regression guard.
    private let authenticatorHolder: AuthProviderHolder

    /// Late-bound authenticator accessor. Captured by the three lazy
    /// sub-objects (`localProxyServer`, `tunnelConnectionPool`,
    /// `tunnelCoordinator`); each invocation dereferences
    /// `authenticatorBox`, so `setAuthenticatorProvider` takes effect
    /// immediately — even after `startProxy()` / `startTunnels()` have
    /// triggered the lazy-var initialization. Resolves the pre-review
    /// footgun where a by-value capture pinned the init-time provider
    /// and later setter calls became silent no-ops.
    ///
    /// Exposed at `package` visibility so tests can verify the
    /// late-binding semantics without wiring a full 407 handshake.
    package let lateBoundAuthenticatorProvider: @Sendable (UpstreamProxy) throws -> ProxyAuthenticator

    /// Replace the authenticator factory closure. Safe to call at any
    /// time — before or after `startProxy()` / `startTunnels()`. The
    /// three lazy sub-objects captured a box-dereferencing closure on
    /// first access; writes through this setter are observed by every
    /// subsequent invocation of those captors (one `os_unfair_lock`
    /// acquire per auth handshake, dwarfed by the handshake itself).
    package func setAuthenticatorProvider(_ provider: @escaping @Sendable (UpstreamProxy) throws -> ProxyAuthenticator) {
        authenticatorHolder.set(provider)
    }
    private static let localPACListenHost = "127.0.0.1"
    /// Sends one relay command to the privileged helper, off this actor: the host runs it on its platform queue. Nil where no helper is
    /// configured (pm-proxy, agent runs): the relay is then unavailable and nothing is sent. Every command is sent from inside a
    /// `dnsLifecycle` effect, so the slot orders them, not the moment they were queued.
    private let relayCommand: (@Sendable (PrivilegedBatchStep) async throws -> Void)?
    /// Whether this process has a TCP relay up in the helper. Gates the
    /// stop command and its log line — 42 of the 73 `stop-tcp-relay`
    /// commands in the field log were issued with no relay running — and
    /// tells `reassertTransparentRelay` there is something to reassert.
    private var tcpRelayActive = false
    /// Advanced by every relay start and stop. The reassert probe runs off
    /// the owner; its result is applied only if no start or stop ran
    /// meanwhile, so a stop during the probe is never followed by a fresh
    /// start (#199).
    private var tcpRelayGeneration: UInt64 = 0
    /// See `startTransparentRelayTimer`.
    private var transparentRelayTimer: DispatchSourceTimer?
    /// Advanced by every stop of `transparentRelayTimer`, a restart's included; a tick acts only under the generation it was armed with.
    private var transparentRelayTimerGeneration: UInt64 = 0
    /// Whether a reassert is in flight, from its tick to its reissue's end. One at a time (`beginRelayReassert`).
    private var transparentRelayReassertInFlight = false
    private static let transparentRelayProbeInterval: TimeInterval = 30
    /// Injectable only so the reassert path is testable without a listener.
    private let relayAcceptProbe: @Sendable (String, Int) -> Bool
    private let healthChecker = HealthChecker()
    /// The orchestrator no longer constructs a concrete PAC
    /// resolver (which would live in `ProxyPAC`, forbidden here by the
    /// import fence). Callers that want PAC routing inject a
    /// `PacEvaluator`; otherwise `pacRoutingEngine` stays `nil` and the
    /// proxy runs with PAC disabled — consumers downstream
    /// (`HTTPProxyHandler`, `SOCKS5Server`, `LocalProxyServer`) already
    /// accept `pacRoutingEngine: PACRoutingEngine?`, so the nil branch
    /// is not new.
    private let pacEvaluator: (any PacEvaluator)?
    /// What the handlers and DoH lookups off the owner read about routing: the direct-mode cause, and the VPN verdict the
    /// DoH route is derived from with it. One value, so a reader that sees a new cause sees its route. Written only by
    /// `setDirectMode(_:)` and `publishVPNVerdictForDNS(connected:)`.
    package struct PublishedRouting: Equatable, Sendable {
        package var cause: DirectModeCause = .none
        /// Whether the last definite VPN verdict is `.connected`.
        package var vpnConnected = false

        package var doHRoute: DoHRoute { .for(vpnConnected: vpnConnected, directMode: cause) }
    }

    private let routingBox = NIOLockedValueBox(PublishedRouting())

    /// Advances on every VPN state change `handleVPNStateChange` acts on. A
    /// connectivity probe captures it first and commits nothing if it
    /// moved: the probe measured a network that is gone, and the newer
    /// transition owns routing now (#155).
    private var routingGeneration: UInt64 = 0

    /// The VPN observations `handleVPNStateChange` applied, by host stamp.
    /// An older observation that arrives after a newer one is dropped.
    private var vpnObservations = VPNObservationOrder()

    /// The verdict every VPN reaction is classified against; `snapshot.vpnState` shows what the monitor last said. Kept across a
    /// stop and a monitor restart: the breakers, held sweeps and PAC answers it describes outlive both.
    private var vpn = VPNReactionHistory()

    /// Probes started, and the latest-started one that committed. Probes
    /// overlap (a VPN handler, the retry timer, the error-rate alarm); one
    /// that finishes after a later-started one committed is older evidence
    /// and yields to it (#155).
    private var probeSerial: UInt64 = 0
    /// Startup gave up re-deciding under a flapping VPN and dropped its PAC
    /// answers; refetch once running (#155).
    private var pacRefetchAfterStart = false
    /// A confirmed disconnect arrived while the listener was stopped: its
    /// routing phase (close every upstream socket if it routes DIRECT) runs
    /// once the start probe decides routing (#156).
    private var disconnectRoutingPending = false
    private var committedProbe: (serial: UInt64, summary: UpstreamProbeSummary)?

    /// Every outbound socket a routing decision opens, for the whole
    /// runtime: both pools, every listener, the transparent proxy. A
    /// confirmed VPN transition closes the ones whose path it removed
    /// (#148, #156). Bounded by what admits those sockets; see
    /// `OutboundSocketRegistry.capacity(for:)`.
    private(set) lazy var sockets = OutboundSocketRegistry(
        capacity: { [configBox] in OutboundSocketRegistry.capacity(for: configBox.current) },
        paths: socketPaths,
        retirementLog: ConnectFailureLog(
            logger: logStore, eventSink: { [eventLog] event in eventLog.append(event) },
            scheduleFlush: ConnectFailureLog.eventLoopScheduler(MultiThreadedEventLoopGroup.singleton)
        )
    )
    private let socketPaths: any SocketPathChecking
    /// When a confirmed transition sweeps again, after its first sweep:
    /// routes keep settling after the VPN report (#156).
    private let strandedResweepDelays: [Duration]
    /// Waits out a re-sweep delay; tests step it by hand.
    private let strandedResweepSleep: @Sendable (Duration) async throws -> Void
    /// How long direct mode waits before reprobing, by cause; tests shorten it.
    private let reprobeInterval: @Sendable (DirectModeCause) -> TimeInterval
    /// The sweeps of the last confirmed transition still to run.
    private var strandedSweeps: Task<Void, Never>?
    /// The confirmed transition whose sweeps have not all run: a flap holds
    /// them, and its recovery runs the re-sweeps.
    private var strandedSweepsOwed: String?
    /// The forwarder's split-DNS table, in a box because its lookups run off the owner. Written only by `swapSplitDNSTable`.
    private let splitDNSBox: NIOLockedValueBox<SplitDNSState>
    /// Whether this network is trusted for the proxies' names, and the probes and prompt that decision waits on (decision 0058).
    let networkTrustCoordinator: NetworkTrustCoordinator
    /// The proxy hosts PAC answers named, for the forwarder's proxy-host path (decision 0051).
    private let pacProxyHosts = PACProxyHosts()
    private let dnsForwarderTuning: DNSForwarderTuning

    /// Phase 4: Monotonic instant of the most recent `.connected → .reasserting`
    /// transition, read from `flapClock.elapsedNow` so a wall-clock step cannot
    /// make the duration negative (#252). Used to compute flap duration for the
    /// `vpn.flap.recovered` event detail and the flap metrics. Cleared when we
    /// leave the reasserting state (either by recovery or by the grace window
    /// expiring into `.disconnected`).
    ///
    /// Phase 6 (revised): rapid-flap coalescing moved to the VPN monitor
    /// (`vpnFlapMinVisibleSeconds` debounce). The orchestrator no longer
    /// tracks `lastFlapRecoveredAt` / `reassertingSuppressed` — sub-window
    /// flaps simply don't reach this layer.
    private var flapStartedAt: ContinuousClock.Instant?
    private let flapClock: VPNFlapClock
    private var directModeReprobeTimer: DispatchSourceTimer?
    /// Advanced by every stop of `directModeReprobeTimer`, a restart's included; a tick acts only under the generation it was armed with.
    private var directModeReprobeGeneration: UInt64 = 0
    private var recentFailureTimestamps: [Date] = []
    private var errorRateReprobeScheduled = false
    /// Last alarm; none fires again within `errorRateCooldown`.
    private var errorRateAlarmAt: Date?
    /// One warning per credential outage.
    private var credentialOutageReported = false
    /// The last network path acted on, and the count of updates since that
    /// changed nothing material (#101). One path and one counter.
    private var networkPathTracker = NetworkPathTracker()
    /// The newest network path seen, settled or not: what the leading-edge
    /// invalidation compares each update with (#198). One path.
    private var networkPathSeen: NetworkPathState?
    /// What the leading edge left owed to the next settled report: whether a path change invalidated since the last one. The
    /// one source of truth for the settle (#198): it clears the DNS answers stored in between, and it owes the refresh even when
    /// the burst settles back on the path last acted on.
    private var networkPathInvalidatedSinceSettle = false

    /// When routing last changed under the proxy: stamped by every VPN
    /// transition and direct-mode change, read by the strict-mode hint probe
    /// so a transient failure is not reported as a No-proxy candidate (#97).
    package let routingTransitions = RoutingTransitionSignal()
    private let strictHintSettleWindow: TimeInterval

    private lazy var directConnectDetector: DirectConnectDetector = {
        DirectConnectDetector(
            group: MultiThreadedEventLoopGroup.singleton,
            logger: logStore,
            // The TTL is canonical seconds: an integer-minute reading would cut 90.5 seconds to 60.
            ttlSeconds: configBox.current.health.directConnectTTL,
            // The detector's connect budget is whole milliseconds at the socket layer, so the
            // canonical probe timeout rounds to the nearest millisecond here. Only the probe budget
            // is rounded; the stored value and the save refusal keep the exact value. The budget is
            // read until a valid value appears, and then latches: a launch with a value the runtime
            // cannot hold refuses probes, and a corrected value is admitted without a relaunch.
            baseTimeoutProvider: { [configBox] in
                DurationUnits.checkedMilliseconds(configBox.current.health.connectionCheckTimeout)
            },
            routingTransitions: routingTransitions,
            strictHintSettleWindow: strictHintSettleWindow,
            eventSink: { [eventLog] event in eventLog.append(event) }
        )
    }()

    /// Readable in-module so tests can see a caller join a running refresh.
    private(set) lazy var pacRoutingEngine: PACRoutingEngine? = {
        guard let pacEvaluator else { return nil }
        return PACRoutingEngine(
            configProvider: { [configBox] in configBox.current },
            resolver: pacEvaluator,
            logger: logStore,
            eventSink: { [eventLog] event in eventLog.append(event) },
            proxyHosts: pacProxyHosts,
            proxyAddresses: proxyAddresses
        )
    }()

    /// The intercept address nothing accepts on (`withdrawIntercepts`), until the next DNS start or stop.
    private let deadInterceptBox = NIOLockedValueBox<String?>(nil)

    /// Internal so a test can hand in, before the first start, a forwarder whose `willBindTCP` holds a start inside its bind.
    lazy var dnsForwarder: LocalDNSForwarder = LocalDNSForwarder(
        group: MultiThreadedEventLoopGroup.singleton,
        logger: logStore,
        configProvider: { [configBox] in configBox.current },
        splitDNSProvider: { [splitDNSBox] in splitDNSBox.withLockedValue { $0.table } },
        networkResolverProvider: { [box = networkTrustCoordinator.stateBox] in box.withLockedValue { $0 } },
        networkTrustHold: networkTrustCoordinator.hold,
        trustSuggestion: TrustSuggestionHooks(
            claim: { [gate = networkTrustCoordinator.suggestionGate] name in gate.withLockedValue { $0.claim(for: name) } },
            report: { [weak self] generation, result in
                Task { @RuntimeActor in
                    self?.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: result)
                }
            }
        ),
        proxyHostsProvider: { [configBox, pacProxyHosts] in
            let config = configBox.current
            return ProxyHostNames(config: config, pacHosts: pacProxyHosts.current(for: config))
        },
        onResolutionRecovered: { [weak self] recovery in
            Task { @RuntimeActor in await self?.handleDNSResolutionRecovered(recovery) }
        },
        doHRoute: { [routingBox] in routingBox.withLockedValue { $0.doHRoute } },
        localProxyPort: { [server = localProxyServer] in server.listeningPort },
        // The origin's address sends the client direct, so it needs what the transparent proxy's own direct fallback needs. Without it
        // the client is refused at the intercept address, as `transparent_proxy.blocked` would refuse it.
        withheldIntercept: { [configBox, routingBox, deadInterceptBox] in
            let cause = routingBox.withLockedValue { $0.cause }
            guard HTTPProxyHandler.directFallbackAllowed(strictMode: configBox.current.strictMode, cause: cause) else { return nil }
            return deadInterceptBox.withLockedValue { $0 }
        },
        // A signal only: the hop reads the running core's counters when it runs. A stop clears them, and a later start's core counts
        // from zero, so a hop that lands after either publishes that operation's counts, never the ones it was queued with.
        onMetrics: { [weak self] in
            Task { @RuntimeActor in
                guard let s = self, s.dnsLifecycle.admitsRunning, let counts = s.dnsForwarder.metricCounts else { return }
                s.snapshot.dnsQueryCount = counts.queries
                s.snapshot.dnsDoHFallbackCount = counts.dohFallbacks
                s.snapshot.dnsCacheHitCount = counts.cacheHits
                s.emitSnapshotCoalesced()
            }
        },
        tuning: dnsForwarderTuning,
        eventSink: { [eventLog] event in eventLog.append(event) }
    )

    /// Conduit's own lookup of its proxies' names (decision 0085).
    package private(set) lazy var proxyAddresses = ProxyAddressLookup(
        system: systemNames,
        logger: logStore,
        eventSink: { [eventLog] event in eventLog.append(event) }
    )
    private let systemNames: any SystemNameRules

    /// On while **Manage system DNS** is on and Conduit runs its DNS. Ends what `expectProxyAddresses` began, and then does what a proxy
    /// start put off meanwhile.
    package func setLooksUpProxyAddresses(_ on: Bool) {
        proxyAddresses.use(on ? dnsForwarder : nil)
        finishStartOnceProxyAddressesAreKnown()
    }

    /// Runs once for a start that put its PAC fetch and its probe off, when the lookup has settled and the listener runs, in either order.
    private func finishStartOnceProxyAddressesAreKnown() {
        guard startAwaitsProxyAddresses, !proxyAddresses.isStarting, isProxyLive, snapshot.runtimeStatus.state != .starting else { return }
        startAwaitsProxyAddresses = false
        emitEvent(.health, "connectivity.startup_resumed", detail: "lookup=\(proxyAddresses.isActive ? "conduit" : "macos")")
        let lifecycle = lifecycleEpoch
        Task {
            async let pacRefreshed: Void = self.refreshPACRouting(force: true)
            await self.probeAndResumeMonitoring(lifecycle: lifecycle)
            await pacRefreshed
        }
    }

    /// Before a Stop of DNS and the proxy together: DNS goes first, and until the proxy is down no lookup may end up with macOS.
    package func closeProxyAddresses() {
        startAwaitsProxyAddresses = false
        proxyAddresses.close()
    }

    /// Conduit's DNS starts right after the proxy, so no proxy's name is asked of macOS until it has started or failed to (decision 0085).
    package func expectProxyAddresses() {
        proxyAddresses.expectForwarder()
    }

    /// A proxy start left its PAC fetch and its probe to `setLooksUpProxyAddresses`: waiting for them would hold up the DNS start they
    /// wait for.
    private var startAwaitsProxyAddresses = false

    lazy var localProxyServer = LocalProxyServer(
        logger: logStore,
        configProvider: { [configBox] in configBox.current },
        directModeProvider: { [routingBox] in
            routingBox.withLockedValue { ($0.cause.isDirect, $0.cause) }
        },
        authenticatorProvider: lateBoundAuthenticatorProvider,
        directConnectDetector: directConnectDetector,
        pacRoutingEngine: pacRoutingEngine,
        auditSink: auditSink is DiscardingConnectionAuditSink ? nil : auditSink,
        onConnectionOpened: { [weak self] info in
            Task { @RuntimeActor in
                guard let s = self else { return }
                s.snapshot.activeConnections.insert(info)
                s.snapshot.runtimeStatus.metrics.openConnections = s.snapshot.activeConnections.count
                s.emitSnapshotCoalesced()
            }
        },
        onConnectionClosed: { [weak self] id in
            Task { @RuntimeActor in
                guard let s = self else { return }
                s.snapshot.activeConnections.remove(id: id)
                s.snapshot.runtimeStatus.metrics.openConnections = s.snapshot.activeConnections.count
                s.emitSnapshotCoalesced()
            }
        },
        onConnectionActivity: { [weak self] activity in
            Task { @RuntimeActor in
                guard let s = self else { return }
                s.snapshot.activeConnections.update(id: activity.connectionID) { info in
                    info.applyActivity(activity)
                }
            }
        },
        onRequestCompleted: { [weak self] outcome, _ in
            Task { @RuntimeActor in
                self?.recordRequestCompletion(outcome)
            }
        },
        eventSink: { [eventLog] event in eventLog.append(event) },
        onListenerRebound: { [weak self] stamp in await self?.publishReboundProxyListener(stamp) },
        portHolderProbe: portHolderProbe,
        sockets: sockets,
        proxyAddresses: proxyAddresses
    )

    private lazy var localPACServer = LocalPACServer(logger: logStore)

    private lazy var autoRecovery = AutoRecovery(
        service: localProxyServer,
        logger: logStore,
        eventSink: { [eventLog] event in eventLog.append(event) }
    )
    private var recoveryGate = RecoveryGate()

    /// Platform probe that names the process holding a contended listen
    /// address. Nil in portable/headless builds; the bind error then names the
    /// address alone. Stored rather than passed through so the lazily-built
    /// `localProxyServer` can read it.
    private let portHolderProbe: (any ListenerPortHolderProbing)?

    private let tunnelAuthHandshakeLimiter = AuthHandshakeLimiter()

    /// Shared by the tunnels and the transparent proxy. Package so a test can see that a tunnel start leaves its connections alone, and
    /// pm-sim that a VPN recovery closes its breakers.
    package lazy var tunnelConnectionPool = ConnectionPool(
        group: MultiThreadedEventLoopGroup.singleton,
        logger: logStore,
        configProvider: { [configBox] in configBox.current },
        authenticatorProvider: lateBoundAuthenticatorProvider,
        authHandshakeLimiter: tunnelAuthHandshakeLimiter,
        eventSink: { [eventLog] event in eventLog.append(event) },
        sockets: sockets,
        proxyAddresses: proxyAddresses
    )

    private lazy var tunnelCoordinator = CONNECTCoordinator(
        pool: tunnelConnectionPool,
        authenticatorProvider: lateBoundAuthenticatorProvider,
        logger: logStore,
        authHandshakeLimiter: tunnelAuthHandshakeLimiter,
        authLimitProvider: { [configBox] in
            let config = configBox.current
            return AuthHandshakeLimiter.Limits(
                total: config.pendingAuthHandshakeGlobalLimit,
                perSource: config.pendingAuthHandshakesPerSource
            )
        },
        eventSink: { [eventLog] event in eventLog.append(event) }
    )

    private let tunnelHealthProber = TunnelHealthProber()

    /// Internal so a test can see which listeners and sessions a start keeps.
    lazy var tunnelForwarder = TunnelForwarder(
        group: MultiThreadedEventLoopGroup.singleton,
        connectCoordinator: tunnelCoordinator,
        connectionPool: tunnelConnectionPool,
        logger: logStore,
        resolverManager: resolverManager,
        eventSink: { [eventLog] event in eventLog.append(event) }
    )

    private var activeOriginResolver: DoHOriginResolver?

    var originResolver: any OriginResolving {
        if let activeOriginResolver { return activeOriginResolver }
        let resolver = DoHOriginResolver(
            logger: logStore,
            configProvider: { [configBox] in configBox.current },
            localProxyPort: { [server = localProxyServer] in server.listeningPort },
            doHRoute: { [routingBox] in routingBox.withLockedValue { $0.doHRoute } },
            eventSink: { [eventLog] event in eventLog.append(event) }
        )
        activeOriginResolver = resolver
        return resolver
    }

    /// Direct dials outlive a stopped listener or forwarder. Retire only caches already in use (#200).
    private func clearDirectPathCaches() {
        activeOriginResolver?.clearCache()
        LinkLocalFailureMemo.resetShared()
    }

    private lazy var transparentProxy = TransparentTCPProxy(
        group: MultiThreadedEventLoopGroup.singleton,
        connectCoordinator: tunnelCoordinator,
        connectionPool: tunnelConnectionPool,
        logger: logStore,
        originResolver: originResolver,
        directModeProvider: { [routingBox] in
            routingBox.withLockedValue { $0.cause }
        },
        strictModeProvider: { [configBox] in configBox.current.strictMode },
        gatewayModeProvider: { [configBox] in configBox.current.gatewayMode },
        eventSink: { [eventLog] event in eventLog.append(event) },
        configProvider: { [configBox] in configBox.current }
    )

    private let resolverManager: (any TunnelResolverApplying)?

    /// Optional probe seam for deterministic network-transition simulations.
    /// Installed hosts use the proxy-semantic network prober below.
    private let connectivityProbe: (@Sendable ([UpstreamProxy]) async -> UpstreamProbeSummary)?

    package init(
        config: ProxyConfig,
        logger: any LogSink = DiscardingLogSink(),
        relayCommand: (@Sendable (PrivilegedBatchStep) async throws -> Void)? = nil,
        authenticatorProvider: (@Sendable (UpstreamProxy) throws -> ProxyAuthenticator)? = nil,
        pacEvaluator: (any PacEvaluator)? = nil,
        auditSink: any ConnectionAuditSink = DiscardingConnectionAuditSink(),
        eventLog: RuntimeEventLog = RuntimeEventLog(),
        resolverManager: (any TunnelResolverApplying)? = nil,
        portHolderProbe: (any ListenerPortHolderProbing)? = nil,
        relayAcceptProbe: @escaping @Sendable (String, Int) -> Bool = { host, port in
            TCPAcceptProbe.accepts(host: host, port: port)
        },
        authFallbackEventGate: RuntimeEventRepeatGate = RuntimeEventRepeatGate(),
        strictHintSettleWindow: TimeInterval = DirectConnectDetector.strictHintSettleWindow,
        connectivityProbe: (@Sendable ([UpstreamProxy]) async -> UpstreamProbeSummary)? = nil,
        socketPaths: any SocketPathChecking = SystemSocketPaths(),
        strandedResweepDelays: [Duration] = [.seconds(2), .seconds(10)],
        strandedResweepSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        directReprobeInterval: @escaping @Sendable (DirectModeCause) -> TimeInterval = ProxyOrchestrator.directReprobeInterval(for:),
        flapClock: VPNFlapClock = .system,
        dnsForwarderTuning: DNSForwarderTuning = DNSForwarderTuning(),
        trustProbe: any TrustedNetworkProbing = UnavailableTrustedNetworkProbe(),
        systemNames: any SystemNameRules = NoSystemNameRules()
    ) {
        self.systemNames = systemNames
        self.dnsForwarderTuning = dnsForwarderTuning
        self.networkTrustCoordinator = NetworkTrustCoordinator(
            prober: trustProbe, eventLog: eventLog, logger: logger,
            holdWait: dnsForwarderTuning.networkTrustHoldWait, sleep: dnsForwarderTuning.sleep
        )
        self.reprobeInterval = directReprobeInterval
        self.flapClock = flapClock
        self.connectivityProbe = connectivityProbe
        self.socketPaths = socketPaths
        self.strandedResweepDelays = strandedResweepDelays
        self.strandedResweepSleep = strandedResweepSleep
        self.relayAcceptProbe = relayAcceptProbe
        self.authFallbackEventGate = authFallbackEventGate
        self.strictHintSettleWindow = strictHintSettleWindow
        self.portHolderProbe = portHolderProbe
        self.resolverManager = resolverManager
        self.auditSink = auditSink
        self.eventLog = eventLog
        let configBox = ProxyConfigBox(config)
        self.configBox = configBox
        self.splitDNSBox = NIOLockedValueBox(
            SplitDNSState(detected: [], table: SplitDNSTable(manual: config.dnsEntries, detected: []))
        )
        // Capture the box once at init for the snapshot-provider closure.
        // `[configBox]` keeps the closure self-contained; reading its
        // `current` property is one lock acquire and one struct copy.
        self.configSnapshotProvider = { [configBox] in configBox.current }
        self.logStore = logger
        self.relayCommand = relayCommand
        // See `authenticatorHolder` doc: a reference-type holder (class +
        // `NIOLock`) reads the factory into a local `let` for invocation,
        // which avoids `NIOLockedValueBox`'s inout copy-in/copy-out
        // reabstraction cycle — the root cause of the closure-stack leak
        // that produced the 2026-04-22 stack overflow.
        let holder = AuthProviderHolder(
            initial: authenticatorProvider ?? { _ in
                throw ProxyAuthenticatorNotConfiguredError()
            }
        )
        self.authenticatorHolder = holder
        self.lateBoundAuthenticatorProvider = { [holder] host in
            try holder.invoke(host)
        }
        // Nil means PAC routing is disabled on this orchestrator instance —
        // `pacRoutingEngine` will stay nil and downstream consumers see the
        // same "no PAC" branch they already handle today for users who left
        // `ProxyConfig.pacRoutingEnabled = false`.
        self.pacEvaluator = pacEvaluator
        networkTrustCoordinator.onDisplayChange = { [weak self] display in self?.publishNetworkTrust(display) }
        networkTrustCoordinator.apply(user: config.dns.trustedNetworks, dismissed: config.dns.dismissedNetworks)
        // The hop reads the tracker when it runs, not the count it was queued with: a stop resets the tracker in its teardown, so a hop
        // landing after the stop publishes zero, not a session count from before it.
        self.tunnelForwarder.sessionTracker.onChange = { [weak self] _ in
            Task { @RuntimeActor in
                guard let s = self else { return }
                s.snapshot.tunnelSessionCount = s.tunnelLifecycle.admitsRunning ? s.tunnelForwarder.sessionTracker.totalActiveSessions : 0
                s.emitSnapshotCoalesced()
            }
        }
    }

    /// Each start takes the next epoch, and each stop supersedes it. A start awaits PAC and probe work before its listener step, so a stop can
    /// run in that window. A start checks its epoch after every suspension and before every physical step, and throws `CancellationError`
    /// once superseded, so it binds and publishes nothing the superseding owner did not expect. The listeners bind and close as effects of
    /// `proxyLifecycle`, one at a time.
    private let proxyLifecycle = PhysicalLifecycle()
    private var lifecycleEpoch: Int { proxyLifecycle.epoch }
    /// The DNS forwarder and the transparent proxy bind and close as its effects, ordered as the proxy listeners are. Internal so a test
    /// can wait for an operation's admission.
    let dnsLifecycle = PhysicalLifecycle()
    /// The tunnel listeners bind, reconcile and close as its effects. Internal so a test can wait for an operation's admission.
    let tunnelLifecycle = PhysicalLifecycle()
    /// Stops whose teardown has not finished. A start admitted while one runs is not an identical start to join: it runs after that stop.
    private var stopsInFlight = 0
    /// Whether a stop's teardown is still running. A start admitted now runs after it, so a caller that would otherwise treat the running
    /// snapshot as "already up" must admit the start instead.
    package var isStopInFlight: Bool { stopsInFlight > 0 }
    /// Whether the runtime is up with no stop in flight. A stop ends the monitors when it is admitted, but publishes `stopped` only when its
    /// teardown ends, so until then the snapshot still reads active. A continuation that resumes in between must not start a monitor or
    /// report the runtime running: a health loop started then outlives the stop, and its next ladder would cold-start the listener.
    private var isProxyLive: Bool { stopsInFlight == 0 && isProxyActive }

    private func ensureStartCurrent(_ epoch: Int) throws {
        try proxyLifecycle.ensureCurrent(epoch)
    }

    /// Runs `body` as the proxy listeners' physical effect for `epoch`; see `PhysicalLifecycle.run`.
    @discardableResult
    private func runPhysicalEffect(epoch: Int, _ body: @escaping @RuntimeActor () async throws -> Void) async throws -> Bool {
        try await proxyLifecycle.run(epoch: epoch, body)
    }

    /// Runs `body`, which cannot fail, as `lifecycle`'s effect for `epoch`. Returns `false` when a newer operation superseded it before it
    /// claimed the slot: the listeners and the snapshot then belong to that operation, and this one leaves both alone.
    @discardableResult
    private func runInfallibleEffect(
        _ lifecycle: PhysicalLifecycle,
        epoch: Int,
        category: LogCategory,
        _ body: @escaping @RuntimeActor () async -> Void
    ) async -> Bool {
        do {
            return try await lifecycle.run(epoch: epoch, body)
        } catch {
            // Unreachable today: the body does not throw, and a lost claim returns `false` rather than throwing. The shared effect runner
            // throws for a bind's body, so the handler stays, and it would mean the claimed effect ran to its end.
            logStore.log(.error, "Listener effect failed: \(error.localizedDescription)", category: category)
            return true
        }
    }

    /// Closes the listeners as the teardown for `epoch`. A teardown that claimed the slot closes what it owns, so nothing it owns is left
    /// open.
    @discardableResult
    private func runTeardown(epoch: Int, scope: CloseScope) async -> Bool {
        await runInfallibleEffect(proxyLifecycle, epoch: epoch, category: .proxy) { await self.tearDownListeners(scope: scope) }
    }

    /// Closes both listeners. Only ever run as the body of a teardown effect, so nothing binds while it closes.
    private func tearDownListeners(scope: CloseScope) async {
        await localPACServer.stop()
        await localProxyServer.stop(scope: scope)
    }

    package func startProxy() async throws {
        // An equivalent start in flight answers with its own completion, its PAC and probe work included, so a caller never takes its
        // `starting` for done: it returns once that start published `running`, and throws what that start threw. One admitted after a stop
        // runs after that stop, and is joinable too. A start already running answers for itself. A stop still in flight is different: it
        // tears down what this start would have found, so this start runs after it instead of returning as though the listeners were up.
        if let inFlight = proxyLifecycle.joinableStart() {
            try await inFlight.value
            return
        }
        let state = snapshot.runtimeStatus.state
        guard (state != .starting && state != .running) || stopsInFlight > 0 else { return }
        // Admitted and published as starting in one turn, so a stop admitted after it always publishes over it.
        let epoch = proxyLifecycle.admit(running: true)
        emitEvent(.lifecycle, "proxy.starting")
        mutateSnapshot {
            $0.runtimeStatus.state = .starting
            $0.proxyError = nil
        }
        try await proxyLifecycle.runStart(epoch: epoch) { try await self.runProxyStart(epoch: epoch) }
    }

    /// The rest of the proxy start admitted at `epoch`, its PAC and probe work, bind and publication, run as `proxyLifecycle`'s joinable
    /// completion.
    private func runProxyStart(epoch: Int) async throws {
        startAwaitsProxyAddresses = false
        do {
            // A VPN report during startup supersedes the probe; the listener
            // is not up yet, so that report reacts to nothing and this probe
            // is still the one that decides routing. Probe again under it.
            var summary = await refreshConnectivityModeForStart()
            try ensureStartCurrent(epoch)
            var decidedUnder = routingGeneration
            applyDeferredDisconnectRouting()
            if !startAwaitsProxyAddresses { await refreshPACRouting(force: true) }
            try ensureStartCurrent(epoch)

            // The listeners bind as one effect, after any effect still running. Each part checks the epoch before it acts, so a stop admitted in
            // between leaves this start nothing to publish. A start superseded before it claims the slot falls to the `ensureStartCurrent` below.
            try await runPhysicalEffect(epoch: epoch) {
                try self.ensureStartCurrent(epoch)
                try await self.localProxyServer.start()
                try self.ensureStartCurrent(epoch)
                try await self.reconcileLocalPACServer(reason: "proxy_start", epoch: epoch)
            }
            try ensureStartCurrent(epoch)
            // A VPN report during those awaits found the listener not yet
            // running and reacted to nothing, yet made the verdict above
            // stale; a disconnect also left its routing phase here. Decide
            // again until none lands in between, so the final verdict, its
            // sweep and `.running` publish in one turn. Bounded: a VPN that
            // keeps flapping gets the probe-less cause for its current state.
            var rederived = 0
            while decidedUnder != routingGeneration {
                guard rederived < Self.startupProbeAttempts else {
                    setDirectMode(deriveDirectModeCause(probeSummary: nil))
                    refreshUpstreamStatuses()
                    applyDeferredDisconnectRouting()
                    summary = UpstreamProbeSummary(results: [])
                    // The last PAC refresh ran on a network that is gone:
                    // drop its answers now and refetch once running, when a
                    // further VPN report is handled as usual.
                    invalidatePACRoutes(reason: vpn.definite == .connected ? .vpnConnected : .vpnDisconnected)
                    pacRefetchAfterStart = true
                    break
                }
                rederived += 1
                emitEvent(.routing, "connectivity.startup_rederived", detail: "attempt=\(rederived) vpn=\(snapshot.vpnState.eventLabel)")
                summary = await refreshConnectivityModeForStart()
                try ensureStartCurrent(epoch)
                decidedUnder = routingGeneration
                applyDeferredDisconnectRouting()
                if !startAwaitsProxyAddresses { await refreshPACRouting(force: true) }
                try ensureStartCurrent(epoch)
            }

            let directCause = snapshot.directModeCause
            mutateSnapshot {
                Self.projectProxyListener(self.localProxyServer, into: &$0.bindings)
                $0.bindings.localPACHost = self.localPACServer.listeningHost
                $0.bindings.localPACPort = self.localPACServer.listeningPort
                $0.upstreamStatuses = self.localProxyServer.upstreamStatuses()
                $0.runtimeStatus.metrics.inboundConnections = self.localProxyServer.inboundConnectionCount
                $0.runtimeStatus.state = .running
                $0.runtimeStatus.metrics.uptimeStartedAt = .now
                $0.runtimeStatus.activeUpstream = directCause.routesClientTrafficDirectly
                    ? "DIRECT"
                    : (summary.bestReachableUpstream?.endpoint ?? self.localProxyServer.activeUpstream())
                if directCause.isDirect {
                    $0.runtimeStatus.lastHealthSummary = directCause.healthSummary
                }
            }
            followProxyListenerInDNS(source: "proxy_started")

            // Put off as well: a health check without the probe's verdict would call proxies that are merely out of reach a failure.
            if !startAwaitsProxyAddresses { reconcileConnectivityMonitors(for: directCause) }
            if pacRefetchAfterStart {
                pacRefetchAfterStart = false
                if !startAwaitsProxyAddresses { await refreshPACRouting(force: true) }
            }
            finishStartOnceProxyAddressesAreKnown()
        } catch {
            // A superseded start owns nothing: the newer operation that superseded it owns the listeners, and its own teardown or start closes
            // or reuses what this one left. Closing here would close what that owner published.
            try ensureStartCurrent(epoch)
            await runTeardown(epoch: epoch, scope: .all)
            // A start or stop admitted during the teardown owns the snapshot now; this failure must not publish over it.
            try ensureStartCurrent(epoch)
            mutateSnapshot {
                $0.runtimeStatus.state = .failed
                $0.proxyError = error.localizedDescription
                $0.bindings.proxyHost = nil
                $0.bindings.proxyPort = nil
                $0.bindings.socksHost = nil
                $0.bindings.socksPort = nil
                $0.bindings.localPACHost = nil
                $0.bindings.localPACPort = nil
            }
            logStore.log(.error, "Failed to start proxy: \(error.localizedDescription)", category: .proxy)
            throw error
        }
    }

    /// Stop the proxy listener.
    ///
    /// Default `scope: .all` matches the prior behavior — used for terminal teardown
    /// (process termination, user toggle-off, manual stop). Pass `.allButDedicated`
    /// from config-driven restart paths so in-flight HTTPS streams established through
    /// the old listener can outlive the listener swap. See `docs/design-vpn-flap-resilience.md`.
    package func stopProxy(scope: CloseScope = .all) async {
        // Supersedes a start still awaiting its PAC, probe or bind work, which then stops at its next check.
        let epoch = proxyLifecycle.admit(running: false)
        stopsInFlight += 1
        defer { stopsInFlight -= 1 }
        emitEvent(.lifecycle, "proxy.stopping")
        healthChecker.stop()
        stopDirectModeReprobeTimer()
        // Superseded before its teardown ran: the newer operation owns the listeners and the snapshot, so this stop has nothing left to publish.
        guard await runTeardown(epoch: epoch, scope: scope) else { return }
        // A start or stop admitted during the teardown owns the state now: a start's `starting` is already published, and writing `stopped`
        // over it would be stale. The connections and counters below describe what this teardown closed, so they are reset either way.
        let superseded = lifecycleEpoch != epoch
        // Phase 4 telemetry: clear the per-flap-recovery state machine so the
        // next start-cycle doesn't compute a duration against a flap that
        // started before the listener went down.
        if !superseded { flapStartedAt = nil }
        mutateSnapshot {
            // `ActiveConnectionStore` rebuilds its index map from the
            // filtered array — the rebuild is rare (only on stop/scope-flush
            // paths), and the alternative (in-place `removeAll(where:)` on
            // the store) would tangle the policy filter into the storage
            // type rather than keeping it as the testable static helper.
            let preserved = Self.preservedActiveConnections(from: $0.activeConnections.ordered, scope: scope)
            $0.activeConnections = ActiveConnectionStore(preserved)
            $0.upstreamStatuses.removeAll()
            $0.runtimeStatus.metrics.openConnections = $0.activeConnections.count
            $0.runtimeStatus.metrics.inboundConnections = 0
            // Phase 7: cumulative flap telemetry resets on stop. The design doc
            // (Phase 7 "Telemetry strip") and OverviewView's `showsTelemetry`
            // comment both promise that the strip is hidden when the proxy is
            // stopped because the counters have been reset — without this reset
            // the strip would reappear on the next start showing carry-over from
            // a previous start-cycle, lying about activity in the new cycle.
            $0.runtimeStatus.metrics.vpnFlapCount = 0
            $0.runtimeStatus.metrics.vpnFlapTotalDuration = 0
            $0.runtimeStatus.metrics.lastVpnFlapAt = nil
            $0.runtimeStatus.metrics.streamsPreservedAcrossFlaps = 0
            // Same rationale as the VPN-flap reset above: the runtime auth
            // outcome (consumed by `OverviewView.authBadge`) describes "what
            // the last handshake actually did". On stop there is no last
            // handshake any more, and on the next start the UI must not
            // carry forward the previous cycle's outcome until a fresh
            // handshake fires. Without this reset, a stop→start cycle
            // would briefly display e.g. "Kerberos → NTLM" from the prior
            // session, violating AGENTS.md's "always derive observability
            // from `ProxyOrchestratorSnapshot`" rule.
            $0.lastAuthOutcome = nil
            $0.lastAuthOutcomeAt = nil
            $0.lastAuthFallbackReason = nil
            if !superseded {
                $0.runtimeStatus.state = .stopped
                $0.runtimeStatus.lastHealthSummary = "Stopped"
            }
            $0.runtimeStatus.activeUpstream = nil
            $0.proxyError = nil
            $0.bindings.proxyHost = nil
            $0.bindings.proxyPort = nil
            $0.bindings.socksHost = nil
            $0.bindings.socksPort = nil
            $0.bindings.localPACHost = nil
            $0.bindings.localPACPort = nil
        }
    }

    /// Pure filter exposed for unit testing: decide which `activeConnections`
    /// entries survive a `stopProxy(scope:)` call. Mirrors the static helper
    /// pattern on `ConnectionPool.connectionIDsToClose(from:scope:)` so the
    /// policy can be locked down without standing up a live orchestrator.
    ///
    /// Policy:
    /// - `.all` / `.idleOnly`: clear the UI snapshot entirely. `.all` is
    ///   terminal teardown (everything closes); `.idleOnly` isn't currently
    ///   used by `stopProxy` but, if it ever is, preserving in-flight entries
    ///   would require a different API surface than `ActiveConnectionInfo`
    ///   carries today — so we keep the conservative "clear" behavior.
    /// - `.allButDedicated`: retain entries with `tunnel == true`. Those
    ///   correspond to long-lived CONNECT/SOCKS tunnels whose accepted child
    ///   channels survive the server-channel close (per SwiftNIO's
    ///   `ServerSocketChannel` lifecycle contract: closing the server stops
    ///   accepting new connections but does not force accepted child channels
    ///   closed) and whose upstream connections are preserved by the pool's
    ///   matching `CloseScope.allButDedicated` filter. Non-tunnel entries
    ///   (in-flight HTTP exchanges) are backed by pool connections that DO
    ///   get closed here; their `onConnectionClosed` callbacks fire promptly
    ///   on the channel-inactive path and remove them by `id` against this
    ///   same snapshot array — so dropping them synchronously here is the
    ///   honest representation.
    ///
    /// Callbacks for preserved entries that close later remain correct: the
    /// orchestrator's `onConnectionClosed` closure does an O(1) lookup via
    /// `ActiveConnectionStore.remove(id:)` against the same persistent
    /// `snapshot.activeConnections` store and either removes on match
    /// (normal case) or no-ops on miss (tolerant to the `.all` terminal
    /// path). The snapshot store identity is stable across stop/start
    /// because `localProxyServer` is a `lazy var` and the `[weak self]`
    /// capture resolves back to this same orchestrator instance.
    package static func preservedActiveConnections(
        from connections: [ActiveConnectionInfo],
        scope: CloseScope
    ) -> [ActiveConnectionInfo] {
        switch scope {
        case .allButDedicated:
            return connections.filter { $0.tunnel }
        case .all, .idleOnly:
            return []
        }
    }

    package func startDNS() async {
        // A start in flight, a config rebind included, answers with its own completion, the forwarder and the transparent proxy together,
        // as `startProxy` does. One running, with no stop admitted since, answers for itself: rebinding would close live listeners for
        // nothing. A DNS config edit rebinds through `restartDNS`; a start after a stop runs after that stop's teardown.
        if let inFlight = dnsLifecycle.joinableStart() {
            await awaitInfallibleStart(category: .network) { try await inFlight.value }
            return
        }
        let state = snapshot.dnsRunState
        guard (state != .starting && state != .running) || !dnsLifecycle.admitsRunning else { return }
        let epoch = dnsLifecycle.admit(running: true)
        await awaitInfallibleStart(category: .network) {
            try await self.dnsLifecycle.runStart(epoch: epoch) { await self.runDNSStart(epoch: epoch) }
        }
    }

    /// Awaits a start whose body cannot fail, its own or one it joined. Its outcome is the snapshot it published; a thrown error is
    /// unreachable today and is logged, as `runInfallibleEffect` does.
    private func awaitInfallibleStart(category: LogCategory, _ start: () async throws -> Void) async {
        do {
            try await start()
        } catch {
            logStore.log(.error, "Listener start failed: \(error.localizedDescription)", category: category)
        }
    }

    /// Binds the forwarder, then the transparent proxy, as one effect for `epoch`, and publishes each only while `epoch` is the latest. A
    /// stop admitted during the bind closes what it bound once the effect ends. A config restart runs this under the epoch it captured, so
    /// it never renews a start that a newer stop took away.
    ///
    /// `priorPort` is the port a restart closed. If the configured one cannot be bound, the forwarder goes back to it: under managed
    /// system DNS the relay still points there, and a forwarder that is down fails every lookup on the Mac (#451).
    private func runDNSStart(epoch: Int, priorPort: Int? = nil) async {
        guard dnsLifecycle.isCurrent(epoch) else { return }
        mutateSnapshot {
            $0.dnsRunState = .starting
            $0.dnsError = nil
        }
        let currentConfig = config

        do {
            try await dnsLifecycle.run(epoch: epoch) {
                // A start superseded after its bind, with a stop admitted between that never ran its teardown, or a failed start that
                // could not release its UDP port, left a bind open: close it first.
                if self.dnsForwarder.listeningPort != nil {
                    await self.closeDNSListeners()
                }
                var portRefusal: String?
                do {
                    try await self.dnsForwarder.start(host: ProxyConfig.dnsForwarderHost, port: currentConfig.dnsForwarderPort)
                } catch {
                    guard let priorPort, priorPort != currentConfig.dnsForwarderPort, self.dnsLifecycle.isCurrent(epoch) else { throw error }
                    portRefusal = try await self.returnForwarder(to: priorPort, from: currentConfig.dnsForwarderPort, after: error)
                }
                guard self.dnsLifecycle.isCurrent(epoch) else { return }
                self.mutateSnapshot {
                    $0.dnsRunState = .running
                    $0.dnsError = portRefusal
                    $0.bindings.dnsHost = self.dnsForwarder.listeningHost
                    $0.bindings.dnsPort = self.dnsForwarder.listeningPort
                }

                if currentConfig.transparentProxyEnabled, !currentConfig.enabledInterceptRules.isEmpty {
                    await self.startTransparentProxy(config: currentConfig, epoch: epoch)
                }
            }
        } catch {
            let message = error.displayDescription
            logStore.log(.warning, "Could not start DNS forwarder on \(ProxyConfig.dnsForwarderHost):\(currentConfig.dnsForwarderPort): \(message)", category: .network)
            // An operation admitted during the bind owns the snapshot now; this failure must not publish over it.
            guard dnsLifecycle.isCurrent(epoch) else { return }
            mutateSnapshot {
                $0.dnsRunState = .failed
                $0.bindings.dnsHost = nil
                $0.bindings.dnsPort = nil
                $0.dnsError = message
            }
        }
    }

    /// Binds the port the forwarder had before an edit whose port `refusal` kept it from. Returns what to show the user.
    private func returnForwarder(to priorPort: Int, from port: Int, after refusal: any Error) async throws -> String {
        do {
            try await dnsForwarder.start(host: ProxyConfig.dnsForwarderHost, port: priorPort)
        } catch {
            logStore.log(.warning, "DNS could not return to port \(priorPort) either: \(error.displayDescription)", category: .network)
            throw refusal
        }
        emitEvent(.config, "dns.port_refused", detail: "port=\(port) kept=\(priorPort) error=\(refusal.displayDescription)")
        let message = "DNS could not use port \(port) and stays on port \(priorPort): \(refusal.displayDescription)"
        logStore.log(.warning, message, category: .network)
        return message
    }

    package func stopDNS() async {
        let epoch = dnsLifecycle.admit(running: false)
        // Superseded before its teardown ran, or during it: the newer operation owns the listeners and the snapshot.
        guard await runInfallibleEffect(dnsLifecycle, epoch: epoch, category: .network, { await self.closeDNSListeners() }),
              dnsLifecycle.isCurrent(epoch) else { return }
        mutateSnapshot {
            $0.dnsRunState = .stopped
            $0.dnsQueryCount = 0
            $0.dnsDoHFallbackCount = 0
            $0.dnsCacheHitCount = 0
            $0.dnsError = nil
            $0.bindings.dnsHost = nil
            $0.bindings.dnsPort = nil
        }
    }

    /// Whether the latest DNS start or stop admitted is a start. It stays true through a restart for a DNS edit, which passes through
    /// `dnsRunState == .stopped`, and through a failed start, so a reader that follows the forwarder reads this beside the run state.
    package var dnsForwarderAdmitted: Bool { dnsLifecycle.admitsRunning }

    /// Restarts the running forwarder on the applied config as one operation under `epoch`, the running start the caller found admitted:
    /// a start or stop admitted after it supersedes the restart, which neither rebinds nor publishes after that operation.
    private func restartDNS(epoch: Int) async {
        let priorPort = snapshot.bindings.dnsPort
        if await runInfallibleEffect(dnsLifecycle, epoch: epoch, category: .network, { await self.closeDNSListeners() }),
           dnsLifecycle.isCurrent(epoch) {
            mutateSnapshot {
                $0.dnsRunState = .stopped
                $0.dnsQueryCount = 0
                $0.dnsDoHFallbackCount = 0
                $0.dnsCacheHitCount = 0
                $0.bindings.dnsHost = nil
                $0.bindings.dnsPort = nil
            }
            await runDNSStart(epoch: epoch, priorPort: priorPort)
        }
        // A start or stop admitted during the teardown or the rebind owns the forwarder and the snapshot now. Not a failure.
        guard !dnsLifecycle.isCurrent(epoch) else { return }
        emitEvent(.config, "config.dns_restart", detail: "reason=dns_section outcome=superseded")
        logStore.log(.info, "Config reload: DNS restart superseded by a start or stop.", category: .network)
    }

    /// Closes the transparent proxy, then the forwarder. Only ever run inside a `dnsLifecycle` effect, so nothing binds while it closes.
    private func closeDNSListeners() async {
        await stopTransparentProxy()
        await dnsForwarder.stop()
    }

    package func startTunnels() async {
        // A start in flight answers with its own completion, as `startProxy` does. One running, with no stop admitted since, answers for
        // itself: rebinding would close live listeners and reset the session count under sessions that outlive them. A config edit has its
        // own reconcile; a start after a stop runs after it.
        if let inFlight = tunnelLifecycle.joinableStart() {
            await awaitInfallibleStart(category: .tunnel) { try await inFlight.value }
            return
        }
        let state = snapshot.tunnelsRunState
        guard ![.starting, .running, .warning].contains(state) || !tunnelLifecycle.admitsRunning else { return }
        let currentConfig = config
        let activeTunnels = currentConfig.tunnelDefinitions.filter(\.enabled)
        guard !activeTunnels.isEmpty else {
            mutateSnapshot {
                $0.tunnelsError = "No tunnel definitions are enabled."
                $0.tunnelsRunState = .failed
                $0.tunnelActiveCount = 0
                $0.tunnelSessionCount = 0
                $0.tunnelDNSOverrideStatus = .notNeeded
                $0.bindings.tunnels = []
            }
            return
        }

        // The tunnels' connect path reads the same durations the health check does. A
        // persisted value the runtime cannot hold stops the start here, not in a conversion.
        if let field = ConnectionPool.firstUnrepresentableExchangeDuration(in: currentConfig) {
            let refusal = RuntimeDurationRefusal(scope: .tunnels, field: field)
            eventLog.append(refusal.event)
            logStore.log(.error, refusal.event.detail ?? refusal.event.event, category: .tunnel)
            mutateSnapshot {
                $0.tunnelsError = refusal.errorDescription
                $0.tunnelsRunState = .failed
                $0.tunnelActiveCount = 0
                $0.tunnelSessionCount = 0
            }
            return
        }

        let validationErrors = Self.validateTunnelDefinitions(in: currentConfig)
        if !validationErrors.isEmpty {
            emitEvent(.config, "config.tunnels_start_rejected", detail: "problems=\(validationErrors.count)")
            for message in validationErrors {
                logStore.log(.error, message, category: .tunnel)
            }
            mutateSnapshot {
                $0.tunnelsError = validationErrors.joined(separator: " ")
                $0.tunnelsRunState = .failed
                $0.tunnelActiveCount = 0
                $0.tunnelSessionCount = 0
                $0.tunnelDNSOverrideStatus = .notNeeded
                $0.bindings.tunnels = []
            }
            return
        }

        let epoch = tunnelLifecycle.admit(running: true)
        mutateSnapshot {
            $0.tunnelsRunState = .starting
            $0.tunnelsError = nil
        }

        if currentConfig.gatewayMode && currentConfig.localHost != currentConfig.effectiveTunnelListenHost {
            logStore.log(
                .notice,
                "Gateway mode is active — proxy listens on \(currentConfig.effectiveListenHost) but tunnel listeners remain on \(currentConfig.effectiveTunnelListenHost).",
                category: .tunnel
            )
        }

        tunnelForwarder.updateLimits(
            maxGlobal: currentConfig.maxTunnelSessions,
            maxPerTunnel: currentConfig.maxSessionsPerTunnel
        )

        // The listeners bind, and publish, as one effect, run as `tunnelLifecycle`'s joinable start. A stop admitted during the bind closes
        // them once the effect ends, so a superseded start publishes nothing and starts no prober.
        await awaitInfallibleStart(category: .tunnel) {
            try await self.tunnelLifecycle.runStart(epoch: epoch) {
                await self.bindTunnelListeners(activeTunnels, config: currentConfig, epoch: epoch)
            }
        }
    }

    /// What the tunnels' status line says about tunnels that did not start, or nil when every one did. A refused tunnel was
    /// never bound (`tunnel.start_refused`), so it is not called a bind failure.
    private static func tunnelStartProblem(failed: Int, refused: Int, noneStarted: Bool) -> String? {
        let refusedText = "\(refused) proxied tunnel(s) refused because the remote host is not a host name or IP address"
        switch (failed, refused) {
        case (0, 0):
            return noneStarted ? "All tunnel listeners failed to bind." : nil
        case (0, _):
            return noneStarted ? "No tunnel started: \(refusedText)." : "\(refusedText)."
        case (_, 0):
            return noneStarted ? "All tunnel listeners failed to bind." : "\(failed) tunnel(s) failed to bind — check logs."
        default:
            return "\(failed) tunnel(s) failed to bind and \(refusedText) — check logs."
        }
    }

    /// The tunnel start's one physical effect for `epoch`: bind the listeners, then publish what bound.
    private func bindTunnelListeners(_ activeTunnels: [TunnelDefinition], config currentConfig: ProxyConfig, epoch: Int) async {
        await runInfallibleEffect(tunnelLifecycle, epoch: epoch, category: .tunnel) {
            // A start superseded after its bind by this one, with a stop admitted between that never ran its teardown, left listeners
            // open: close those listeners first, so nothing binds twice. Only the listeners: the pool is shared with the transparent proxy,
            // and a start leaves its connections alone. A first start finds no listener and closes nothing.
            if !self.tunnelForwarder.listenersByID.isEmpty {
                await self.tunnelForwarder.stop()
            }
            let result = await self.tunnelForwarder.start(
                tunnels: activeTunnels,
                listenHost: currentConfig.effectiveTunnelListenHost
            )
            if result.started == 0 {
                await self.closeTunnelListeners()
            }
            guard self.tunnelLifecycle.isCurrent(epoch) else { return }

            if result.started == 0 {
                self.mutateSnapshot {
                    $0.tunnelsRunState = .failed
                    $0.tunnelsError = Self.tunnelStartProblem(failed: result.failed, refused: result.refused, noneStarted: true)
                    $0.tunnelActiveCount = 0
                    $0.tunnelSessionCount = 0
                    $0.tunnelDNSOverrideStatus = .notNeeded
                    $0.bindings.tunnels = []
                }
            } else {
                self.mutateSnapshot {
                    $0.tunnelDNSOverrideStatus = result.dnsOverrideStatus
                    $0.bindings.tunnels = result.bindings
                    $0.tunnelSessionCount = self.tunnelForwarder.sessionTracker.totalActiveSessions
                    $0.tunnelsRunState = .running
                    $0.tunnelActiveCount = result.started
                    if let problem = Self.tunnelStartProblem(failed: result.failed, refused: result.refused, noneStarted: false) {
                        $0.tunnelsError = problem
                    }
                }
            }

            self.logStore.log(.notice, "Protocol tunnels started: \(result.started) active, \(result.failed) failed to bind, \(result.refused) refused.", category: .tunnel)

            if result.started > 0 {
                self.startTunnelHealthProbing(epoch: epoch)
            }
        }
    }

    /// Closes every tunnel listener and the tunnels' upstream pool, which the transparent proxy shares. Run only by an explicit stop and by
    /// a start whose every bind failed, as before the lifecycle; only ever inside a `tunnelLifecycle` effect, so nothing binds while it
    /// closes.
    private func closeTunnelListeners() async {
        await tunnelForwarder.stop()
        tunnelConnectionPool.closeAll()
    }

    /// Probes the published bindings for `epoch`. A result that lands after a newer start or stop describes listeners that operation
    /// replaced or closed, so it is dropped.
    private func startTunnelHealthProbing(epoch: Int) {
        let targets = snapshot.bindings.tunnels.map { (id: $0.id, host: $0.localHost, port: $0.localPort) }
        tunnelHealthProber.start(interval: 30, tunnels: { targets }) { [weak self] results in
            self?.applyTunnelHealth(results, epoch: epoch)
        }
    }

    /// One event and one snapshot for the whole tick, including any run-state transition.
    func applyTunnelHealth(_ results: [UUID: Bool], epoch: Int) {
        guard tunnelLifecycle.isCurrent(epoch) else { return }
        var bindings = snapshot.bindings.tunnels
        var changed = 0
        for index in bindings.indices {
            if let healthy = results[bindings[index].id], healthy != bindings[index].healthy {
                bindings[index].healthy = healthy
                changed += 1
            }
        }
        guard changed > 0 else { return }
        let unhealthy = bindings.count(where: { !$0.healthy })
        let event = RuntimeEvent(kind: .health, event: "tunnel.health_changed", detail: "changed=\(changed) unhealthy=\(unhealthy)")
        eventLog.append(event)
        logStore.log(unhealthy == 0 ? .notice : .warning, "\(event.event): \(event.detail ?? "")", category: .tunnel)
        mutateSnapshot { snapshot in
            snapshot.bindings.tunnels = bindings
            if unhealthy > 0 && snapshot.tunnelsRunState == .running {
                snapshot.tunnelsRunState = .warning
            } else if unhealthy == 0 && snapshot.tunnelsRunState == .warning {
                snapshot.tunnelsRunState = .running
            }
        }
    }

    /// Reconciles the running tunnels as one effect under the latest epoch, which is the start that bound them. Stopped tunnels stay
    /// stopped: after a stop, or before any start, there is nothing to reconcile, and a stop admitted during the reconcile closes what it
    /// bound once the effect ends.
    package func reconcileTunnels() async {
        guard tunnelLifecycle.admitsRunning else { return }
        let epoch = tunnelLifecycle.epoch
        let currentConfig = config

        // Mirror the boundary-validation that `startTunnels()` runs (empty remote host,
        // out-of-range port, reserved-port collision, duplicate local port). Without this,
        // an invalid hot-reload edit reached `tunnelForwarder.reconcile()` and surfaced as
        // a per-binding bind failure (or worse, silently shadowed another module's port).
        //
        // Unlike `startTunnels()` we do NOT zero the snapshot or flip `tunnelsRunState` to
        // `.failed` on rejection — the currently-bound listeners are still serving traffic
        // and would diverge from the snapshot. Instead, abort the reconcile, surface the
        // validation errors via `tunnelsError` + a structured event, and leave the
        // already-running bindings in place so an unrelated typo in the config can't tear
        // down healthy tunnels.
        let validationErrors = Self.validateTunnelDefinitions(in: currentConfig)
        if !validationErrors.isEmpty {
            rejectTunnelReload(validationErrors)
            return
        }

        tunnelForwarder.updateLimits(
            maxGlobal: currentConfig.maxTunnelSessions,
            maxPerTunnel: currentConfig.maxSessionsPerTunnel
        )
        await runInfallibleEffect(tunnelLifecycle, epoch: epoch, category: .tunnel) {
            let previousListeners = self.tunnelForwarder.listenersByID
            let result = await self.tunnelForwarder.reconcile(
                newDefinitions: currentConfig.tunnelDefinitions,
                listenHost: currentConfig.effectiveTunnelListenHost
            )
            guard self.tunnelLifecycle.isCurrent(epoch) else { return }
            self.mutateSnapshot {
                $0.tunnelDNSOverrideStatus = result.dnsOverrideStatus
                // Carry a failed probe across a metadata edit, never across a rebind with the same definition ID (#437).
                let unhealthy = Set($0.bindings.tunnels.filter { !$0.healthy }.map(\.id))
                $0.bindings.tunnels = result.bindings.map { binding in
                    guard unhealthy.contains(binding.id), let previous = previousListeners[binding.id],
                          previous === self.tunnelForwarder.listenersByID[binding.id] else { return binding }
                    var kept = binding
                    kept.healthy = false
                    return kept
                }
                $0.tunnelSessionCount = self.tunnelForwarder.sessionTracker.totalActiveSessions
                $0.tunnelActiveCount = result.started
                // Derive run state from the preserved-healthy set so `.warning` survives a reload
                // instead of being unconditionally overwritten with `.running`.
                if result.started == 0 {
                    $0.tunnelsRunState = .stopped
                } else if $0.bindings.tunnels.contains(where: { !$0.healthy }) {
                    $0.tunnelsRunState = .warning
                } else {
                    $0.tunnelsRunState = .running
                }
                $0.tunnelsError = Self.tunnelStartProblem(failed: result.failed, refused: result.refused, noneStarted: false)
            }
            self.logStore.log(.notice, "Tunnel reconciliation: \(result.started) active, \(result.failed) failed to bind, \(result.refused) refused.", category: .tunnel)

            // Re-snapshot the prober targets against the reconciled binding set.
            // `startTunnelHealthProbing` captures `bindings` at call time, so without this
            // the prober would keep probing the pre-reconciliation target list and miss
            // any tunnels that were added, removed, or re-bound.
            self.tunnelHealthProber.stop()
            if result.started > 0 {
                self.startTunnelHealthProbing(epoch: epoch)
            }
        }
    }

    package func stopTunnels() async {
        let epoch = tunnelLifecycle.admit(running: false)
        tunnelHealthProber.stop()
        // Superseded before its teardown ran, or during it: the newer operation owns the listeners and the snapshot.
        guard await runInfallibleEffect(tunnelLifecycle, epoch: epoch, category: .tunnel, { await self.closeTunnelListeners() }),
              tunnelLifecycle.isCurrent(epoch) else { return }
        mutateSnapshot {
            $0.tunnelsRunState = .stopped
            $0.tunnelActiveCount = 0
            $0.tunnelSessionCount = 0
            $0.tunnelsError = nil
            $0.tunnelDNSOverrideStatus = .notNeeded
            $0.bindings.tunnels = []
        }
        logStore.log(.notice, "Protocol tunnels stopped.", category: .tunnel)
    }

    /// Non-fatal: a failed fetch keeps the validated routing. The engine
    /// emits `pac.refresh_failed` and logs it; nothing to add here.
    package func refreshPACRouting(force: Bool = false, honorBackoff: Bool = false) async {
        guard let pacRoutingEngine else { return }
        try? await pacRoutingEngine.refresh(force: force, honorBackoff: honorBackoff)
    }

    package func handleSystemWake() async {
        logStore.log(.notice, "System woke from sleep — refreshing PAC and re-probing upstreams.", category: .network)
        directConnectDetector.clearCache()
        // Recycle the DNS forwarder's DoH `URLSession`s before anything else
        // touches the network. Their TCP connection pool and host-resolution
        // cache survive system sleep, and on a VPN-while-asleep wake they get
        // pinned to the now-defunct utun route — every subsequent DoH lookup
        // hits `timeoutIntervalForRequest` and the user sees
        // ERR_NAME_NOT_RESOLVED for every internet hostname. macOS does
        // eventually invalidate them on a real VPN reconnect, but plain wake
        // doesn't always trigger that path; this makes recovery deterministic
        // regardless of how the OS feels about emitting a network-change
        // notification on this particular wake.
        clearDirectPathCaches()
        resetDNSTransportsForRecovery(source: "system_wake")
        networkTrustCoordinator.invalidateProbes()
        // Wake is the one Tier-C-shaped event where we DO want a probe in
        // addition to the PAC refresh: sleep can hide network changes that
        // wouldn't fire NWPathMonitor or our SCDynamicStore observer (e.g.
        // the upstream rotated DNS while we were asleep). Tier B will catch
        // any utun changes independently; this probe covers the upstream side.
        await refreshPACRouting(force: true)
        await probeAndResumeMonitoring()
    }

    private func probeAndResumeMonitoring(lifecycle: Int? = nil) async {
        // nil: a VPN report, or a stop or start, during the probe owns routing now.
        guard let summary = await refreshConnectivityMode(lifecycle: lifecycle), isProxyActive else { return }
        let cause = snapshot.directModeCause
        if cause.isDirect {
            // A reachable upstream says nothing about the tunnel: a flap ends only with the reading the host asked the VPN
            // monitor for on this wake.
            mutateSnapshot {
                $0.runtimeStatus.lastHealthSummary = cause.healthSummary
                if cause.routesClientTrafficDirectly {
                    $0.runtimeStatus.activeUpstream = "DIRECT"
                } else {
                    $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                }
            }
            reconcileConnectivityMonitors(for: cause)
        } else {
            resumeConnectivityMonitoring(summary: summary)
        }
    }

    private static func projectProxyListener(_ server: LocalProxyServer, into bindings: inout ProxyOrchestratorBindings) {
        bindings.proxyHost = server.listeningHost
        bindings.proxyPort = server.listeningPort
        bindings.socksHost = server.socksListeningHost
        bindings.socksPort = server.socksListeningPort
    }

    private func publishReboundProxyListener(_ stamp: ListenerStamp) {
        let startHasPublished = snapshot.bindings.proxyPort != nil
        guard localProxyServer.listenerStamp == stamp, isProxyLive, startHasPublished else { return }
        let before = snapshot.bindings
        var projected = before
        Self.projectProxyListener(localProxyServer, into: &projected)
        guard projected != before else { return }
        mutateSnapshot { $0.bindings = projected }
        followProxyListenerInDNS(source: "listener_rebound")
        if localPACServer.isRunning {
            emitEvent(.routing, "local_pac.updated", detail: "reason=listener_rebound")
            localPACServer.updateScript(localPACScript())
        }
        onEvent?(.proxyListenerRebound)
    }

    /// Compares the route the forwarder holds, not the previous binding: a stop clears the binding, so a restart on a new fixed port
    /// would compare the new port with itself.
    private func followProxyListenerInDNS(source: String) {
        guard dnsLifecycle.admitsRunning, dnsForwarder.doHLocalProxyRouteIsStale else { return }
        activeOriginResolver?.clearCache()
        resetDNSTransportsForRecovery(source: source)
    }

    package func simulateProxyListenerLossForTesting() async { await localProxyServer.simulateListenerLossForTesting() }

    /// Recycle the DNS forwarder's DoH transports and emit a structured event.
    /// Single funnel for both wake- and VPN-recovery-driven session resets so
    /// the event surface is uniform and the call sites stay one-liners. Safe
    /// to call when the forwarder is stopped (the forwarder itself no-ops in
    /// that case). The event uses `.health` kind because the DoH transports
    /// are upstream services whose reachability is being restored — same
    /// semantic family as the upstream-proxy probes that drive direct-mode
    /// transitions. Detail string is kept compact (`source=<reason>`) so log
    /// pipelines and `pmctl` can group on it without parsing prose.
    private func resetDNSTransportsForRecovery(source: String) {
        dnsForwarder.resetUpstreamTransports(reason: source)
        emitEvent(.health, "dns.transports_reset", detail: "source=\(source)")
    }

    /// Closes the breakers and drops the silences of every pool that dials an upstream. What they recorded was on the path the VPN just
    /// replaced, and a pool left out keeps passing over an upstream that has recovered.
    private func resetUpstreamCircuitsAfterFlap() {
        localProxyServer.resetCircuitsAfterFlap()
        tunnelConnectionPool.resetCircuitsAfterFlap()
    }

    /// Ends the current flap and returns its monotonic duration in seconds, or 0 when no flap start was recorded.
    private func takeFlapDuration() -> TimeInterval {
        defer { flapStartedAt = nil }
        return flapStartedAt.map(flapClock.secondsSince) ?? 0
    }

    /// Phase 4 transition table for `VPNObservedState`. Implements the design-doc
    /// invariants:
    ///
    /// * `.reasserting` → silent grace state. Stop health checker, set cause
    ///   `.transientNetworkChange`. **Do not** close any pool channel. **Do
    ///   not** reprobe upstreams. Active streams ride out the flap via TCP
    ///   keepalive — see AGENTS.md NEVER rule.
    /// * `.reasserting → .connected` → flap recovered. Reset breakers,
    ///   reprobe once, resume health checks. Emit `vpn.flap.recovered` with
    ///   duration + active-tunnel count preserved.
    /// * `* → .disconnected(.userInitiated)` → user clicked Disconnect.
    ///   Set cause `.vpnDisconnected` immediately, slow reprobe cadence (60 s).
    ///   Close the tunnels the disconnect stranded: orphaned addresses before
    ///   the probe, the rest of the upstream channels once it routes DIRECT
    ///   (#148).
    /// * `* → .disconnected(.networkLost)` → grace expired. Same as above but
    ///   logged at `.warning`.
    /// * `* → .disconnected(.unknown)` → tier-C-only fallback. Treat as
    ///   `.networkLost` for now.
    /// * `.disconnected → .connected` → VPN came back from a real outage.
    ///   Reset breakers, full reprobe, exit direct mode if any upstream reachable.
    ///   Close the DIRECT tunnels dialed while it was down (#148).
    /// * `* → .unknown` → the monitor cannot read the store. Routing holds;
    ///   only the pending sweeps wait. Every transition above is judged
    ///   against the last definite verdict, never `.unknown` (`VPNReactionHistory`),
    ///   so `.reasserting → .unknown → .connected` is a flap recovery, and
    ///   the same verdict after a blind reading does nothing else but resume
    ///   the held sweeps, except `.reasserting`, which keeps holding them.
    ///   A wake ends no flap itself: the reading the host asks the monitor
    ///   for on that wake does.
    ///
    /// `interfaceName` is the utun the observer says carries a `.connected`
    /// verdict; it is stored for display and ignored for any other state.
    ///
    /// `sequence` is the host's `VPNObservationSequencer` stamp, taken when
    /// the monitor reported. Hosts deliver each report in its own task, so
    /// an older report can arrive after a newer one; it is dropped with
    /// `vpn.observation_stale` rather than applied over the newer state.
    package func handleVPNStateChange(_ state: VPNObservedState, interfaceName: String? = nil, sequence: UInt64? = nil) async {
        if let sequence, !vpnObservations.admit(sequence) {
            let event = RuntimeEvent(
                kind: .vpn, event: "vpn.observation_stale",
                detail: "state=\(state.eventLabel) sequence=\(sequence) applied=\(vpnObservations.applied)"
            )
            eventLog.append(event)
            logStore.log(.info, "VPN report dropped as stale: \(event.detail ?? "")", category: .network)
            // The newer state that was applied runs its own sweeps.
            return
        }
        let previous: VPNReactionHistory.Definite?
        switch vpn.record(state, tunnel: interfaceName) {
        case nil:
            return
        case .blinded:
            // The monitor cannot read the store. Nothing it reported is known to have changed, so routing holds and so does every
            // reaction to the last definite verdict; only the sweeps wait, since a path missing now may be a flap the gap hides.
            mutateSnapshot {
                $0.vpnState = vpn.observed
                $0.vpnInterfaceName = vpn.shownTunnel
            }
            holdStrandedSweeps()
            return
        case .confirmed(let afterBlind, let tunnelReplaced):
            // Same verdict, possibly a different tunnel carrying it (a second
            // VPN came up and the first went away). The name the UI shows
            // follows the observer, and a tunnel that replaced another took
            // the old one's address and routes with it, so its sockets are
            // swept like any confirmed transition. After a blind reading the
            // held sweeps resume, as after a flap: the verdict did not change.
            mutateSnapshot {
                $0.vpnState = vpn.observed
                $0.vpnInterfaceName = vpn.shownTunnel
            }
            if tunnelReplaced {
                clearDirectPathCaches()
                startStrandedSweeps(transition: "tunnel_changed")
            } else if afterBlind, vpn.definite != .reasserting {
                resumeStrandedSweeps(recovered: "blind_recovered")
            }
            return
        case .transition(let from):
            previous = from
        }
        // Routing is unsettled until this returns, reprobe included, and for
        // the strict-mode hint's settle window after (#97).
        routingTransitions.begin()
        defer { routingTransitions.end() }
        routingGeneration &+= 1
        let generation = routingGeneration

        if state != .reasserting { clearDirectPathCaches() }
        publishVPNVerdictForDNS(connected: state == .connected)
        mutateSnapshot {
            $0.vpnState = vpn.observed
            $0.vpnInterfaceName = vpn.shownTunnel
        }
        // A confirmed transition closes the sockets whose path it removed,
        // whatever the probe decides, now and again as routes settle
        // (#148, #156). A flap holds the pending sweeps: a route missing
        // mid-flap is not a gone path. With the listener stopped (a config
        // restart in flight) the sweeps still run, since preserved tunnels
        // outlive the restart, and the routing phase waits for the start probe.
        switch state {
        case .disconnected:
            disconnectRoutingPending = !isProxyActive
            startStrandedSweeps(transition: "disconnected")
        case .connected where previous == .reasserting:
            disconnectRoutingPending = false
            resumeStrandedSweeps(recovered: "flap_recovered")
        case .connected:
            disconnectRoutingPending = false
            startStrandedSweeps(transition: "connected")
        case .reasserting, .unknown:
            holdStrandedSweeps()
        }

        // Reactions are skipped while the proxy listener is stopped — there's
        // nothing to react WITH. The UI snapshot still mirrors the state above.
        // Port tunnels and the transparent proxy outlive a proxy-only Stop,
        // so a recovery still closes their pool's breakers.
        guard isProxyActive else {
            switch (previous, state) {
            case (.reasserting?, .connected), (.disconnected?, .connected):
                tunnelConnectionPool.resetCircuitsAfterFlap()
            default:
                break
            }
            return
        }

        switch state {

        case .reasserting:
            // Phase 6 (revised): if we reach .reasserting at all, the underlying
            // utun has been inactive for >= vpnFlapMinVisibleSeconds — sub-window
            // blips never get here (the monitor's flap timer absorbs them). So no
            // coalesce/suppression logic at this layer.

            // Silent grace window. Active streams stay alive — that's the whole
            // point. The kernel preserves TCP across the underlying network
            // change; our control plane just needs to not panic.
            flapStartedAt = flapClock.elapsedNow()
            healthChecker.stop()
            stopDirectModeReprobeTimer()
            // Direct-mode transition without a probe. The cause derivation below
            // will return .transientNetworkChange because `vpn.definite` was
            // already set above.
            setDirectMode(deriveDirectModeCause(probeSummary: nil))
            mutateSnapshot {
                $0.runtimeStatus.lastHealthSummary = DirectModeCause.transientNetworkChange.healthSummary
            }
            // Note: NO startDirectModeReprobeTimer here. We're not in a
            // "find an upstream" loop — we're waiting for the underlying
            // network to recover. Either the VPN observer fires .connected
            // (recovery handled below) or the grace expires into .networkLost.
            emitEvent(.vpn, "vpn.flap.start")
            logStore.log(.notice, "VPN flap detected — preserving active streams, holding routing decisions.", category: .network)

        case .connected:
            // Revoke VPN-off DIRECT before the first await. Otherwise clients
            // arriving while PAC/probes refresh dial origins on the new VPN
            // under the old off-VPN permission and can hang until timeout.
            // This changes new routing; established tunnels stay open except the
            // DIRECT ones dialed while the VPN was down (closed below, #148).
            let reconnectCause = deriveDirectModeCause(probeSummary: nil)
            let event = RuntimeEvent(kind: .vpn, event: "vpn.reconnecting",
                                     detail: "prior_cause=\(snapshot.directModeCause.rawValue) pending_cause=\(reconnectCause.rawValue) probe=pending")
            eventLog.append(event)
            logStore.log(.notice, "VPN routing: \(event.detail ?? "")", category: .network)
            // Invalidate old off-VPN answers before publishing the new cause
            // to request handlers; publication can immediately admit traffic.
            if previous != .reasserting { invalidatePACRoutes(reason: .vpnConnected) }
            // Prepare recovery state before admitting upstream traffic too:
            // clients must not see old breaker holds or utun-pinned DoH pools.
            switch previous {
            case .reasserting?:
                resetUpstreamCircuitsAfterFlap()
                resetDNSTransportsForRecovery(source: "vpn_flap_recovered")
            case .disconnected?:
                resetUpstreamCircuitsAfterFlap()
                resetDNSTransportsForRecovery(source: "vpn_reconnected")
            case nil, .connected?:
                if snapshot.dnsRunState == .running {
                    resetDNSTransportsForRecovery(source: "vpn_connected")
                }
            }
            setDirectMode(reconnectCause)
            stopDirectModeReprobeTimer()
            // Recovery path. Two flavors based on what state we came from:
            //   .reasserting → .connected: flap recovered. Hot path; reset
            //                              breakers, reprobe once for sanity.
            //   .disconnected → .connected: real outage ended. Same actions
            //                              but log differently.
            //   nil → .connected: cold start (no definite verdict yet);
            //                     run a normal probe + state update.
            let activeTunnels = snapshot.activeConnections.ordered.filter { $0.tunnel }.count
            switch previous {
            case .reasserting?:
                // Phase 6 (revised): every .reasserting -> .connected we see
                // here is a real (super-min-visible) flap recovery; the flap timer
                // already absorbed sub-window blips. No suppression needed.
                let recoveredAt = flapClock.wallNow()
                let durationSeconds = takeFlapDuration()
                let durationMS = Int(durationSeconds * 1_000)
                // nil: a newer VPN report owns routing and reports its own outcome.
                guard let summary = await refreshConnectivityMode() else { return }
                resumeConnectivityMonitoring(summary: summary)
                // Phase 7: telemetry update. Only super-min-visible flaps reach
                // this branch (the flap timer absorbs sub-window blips), so every
                // increment here corresponds to a user-visible flap event —
                // matching the strip's "Flaps N" / "Preserved N" semantics.
                mutateSnapshot {
                    $0.runtimeStatus.metrics.vpnFlapCount += 1
                    $0.runtimeStatus.metrics.vpnFlapTotalDuration += durationSeconds
                    $0.runtimeStatus.metrics.lastVpnFlapAt = recoveredAt
                    $0.runtimeStatus.metrics.streamsPreservedAcrossFlaps += activeTunnels
                }
                emitEvent(.vpn, "vpn.flap.recovered",
                          detail: "duration=\(durationMS)ms streamsPreserved=\(activeTunnels)")
                logStore.log(.notice,
                             "VPN flap recovered after \(durationMS) ms — \(activeTunnels) active tunnel(s) preserved.",
                             category: .network)
            case .disconnected?:
                async let pacRefreshed: Void = refreshPACRouting(force: true)
                let summary = await refreshConnectivityMode()
                if let summary { resumeConnectivityMonitoring(summary: summary) }
                await pacRefreshed
                // A newer VPN report (during the probe or the PAC refresh)
                // owns routing and reports its own outcome.
                guard summary != nil, generation == routingGeneration else { return }
                emitEvent(.vpn, "vpn.connected")
                logStore.log(.notice, "VPN reconnected — re-probing upstreams.", category: .network)
            case nil, .connected?:
                // Cold start: the first definite verdict is .connected. The PAC
                // loaded at proxy start may predate the VPN (login before the
                // VPN client connects), so its answers go first. Recycle DoH
                // transports when the forwarder is running so a connect-while-app-
                // is-up (or post-start VPN attach) does not reuse stale utun-pinned
                // URLSession pools.
                async let pacRefreshed: Void = refreshPACRouting(force: true)
                let summary = await refreshConnectivityMode()
                if let summary { resumeConnectivityMonitoring(summary: summary) }
                await pacRefreshed
                // A newer VPN report (during the probe or the PAC refresh)
                // owns routing and reports its own outcome.
                guard summary != nil, generation == routingGeneration else { return }
                emitEvent(.vpn, "vpn.connected")
            }

        case .disconnected(let reason):
            // Definitive VPN disconnect, but not necessarily "off corporate
            // network": on-prem users have no VPN utun while the upstream proxy
            // is still reachable. Run the lightweight proxy-semantic probe
            // (CONNECT without credentials) before deciding whether to force
            // DIRECT. The PAC answers are from on the VPN; an on-prem user
            // keeps routing by PAC, and so does anyone once direct mode ends.
            // The address phase already ran, before the listener check.
            invalidatePACRoutes(reason: .vpnDisconnected)
            async let pacRefreshed: Void = refreshPACRouting(force: true)
            flapStartedAt = nil
            healthChecker.stop()
            guard let summary = await refreshConnectivityMode() else {
                // A newer VPN report ran during the probe and owns routing
                // now; sweeping on this stale verdict would close channels
                // it set up, and its own handler reports the outcome.
                migrateUpstreamChannelsAfterVPNDisconnect(reason: reason, routesDirect: false, superseded: true)
                await pacRefreshed
                return
            }
            let cause = snapshot.directModeCause
            // A stop admitted during the probe owns the status and the monitors. The sweep below is this transition's own and still runs,
            // but a stopped runtime is not marked running, nor its health loop started again.
            let stillActive = isProxyLive
            if stillActive {
                mutateSnapshot {
                    if cause.routesClientTrafficDirectly {
                        $0.runtimeStatus.lastHealthSummary = cause.healthSummary
                        $0.runtimeStatus.activeUpstream = "DIRECT"
                        // This verdict owns the status: a recovery ladder this
                        // disconnect superseded may have set `.degraded` from
                        // the cause before it (#155).
                        $0.runtimeStatus.state = .running
                    } else {
                        $0.runtimeStatus.lastHealthSummary = summary.bestReachableUpstream.map {
                            "Healthy via \($0.endpoint)"
                        } ?? $0.runtimeStatus.lastHealthSummary
                        $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                        $0.runtimeStatus.state = .running
                    }
                }
            }
            migrateUpstreamChannelsAfterVPNDisconnect(reason: reason, routesDirect: cause.routesClientTrafficDirectly, superseded: false)
            if stillActive { reconcileConnectivityMonitors(for: cause) }
            await pacRefreshed
            // A newer VPN report during the PAC refresh reports its own outcome.
            guard generation == routingGeneration else { return }
            switch reason {
            case .userInitiated:
                emitEvent(.vpn, "vpn.disconnected.user")
                if cause.routesClientTrafficDirectly {
                    logStore.log(.notice, "VPN disconnected (user-initiated) — direct mode active.", category: .network)
                } else {
                    logStore.log(.notice, "VPN disconnected (user-initiated) — upstream proxy still reachable; proxy routing remains active.", category: .network)
                }
            case .networkLost:
                emitEvent(.vpn, "vpn.disconnected.lost")
                if cause.routesClientTrafficDirectly {
                    logStore.log(.warning, "VPN disconnected (network lost) — direct mode active.", category: .network)
                } else {
                    logStore.log(.notice, "VPN disconnected (network lost) — upstream proxy still reachable; proxy routing remains active.", category: .network)
                }
            case .unknown:
                emitEvent(.vpn, "vpn.disconnected.lost", detail: "tier-C fallback")
                if cause.routesClientTrafficDirectly {
                    logStore.log(.warning, "VPN unreachable (no Tier B signal) — direct mode active.", category: .network)
                } else {
                    logStore.log(.notice, "VPN unreachable (no Tier B signal) — upstream proxy still reachable; proxy routing remains active.", category: .network)
                }
            }

        case .unknown:
            // `vpn.record` returns `.blinded` for it, handled above.
            break
        }
    }

    /// A confirmed transition (never a flap: `.reasserting` keeps every
    /// stream) closes every tracked socket whose path it removed: its local
    /// address is gone, or the kernel would now reach its peer through
    /// another interface. Clients get an EOF at once and reconnect along the
    /// new routing instead of stalling into a 60 s+ timeout (#148, #156).
    /// Each pass is one `vpn.tunnels_migrated phase=paths` event; a later
    /// pass reports only when it found something.
    private func startStrandedSweeps(transition: String) {
        strandedSweepsOwed = transition
        runStrandedSweeps(transition: transition, immediately: true)
    }

    private func holdStrandedSweeps() {
        strandedSweeps?.cancel()
        strandedSweeps = nil
    }

    /// A flap recovered: the transition before it still owes its re-sweeps.
    /// Otherwise one pass closes the sockets whose local address is gone (a
    /// tunnel back on another address): a missing address after recovery,
    /// unlike a missing route mid-flap, does not come back. It waits the
    /// first re-sweep delay, since IPv6 addresses can return after the IPv4
    /// one the recovery was declared on.
    private func resumeStrandedSweeps(recovered: String) {
        if let transition = strandedSweepsOwed {
            runStrandedSweeps(transition: transition, immediately: false)
        } else {
            runStrandedSweeps(transition: recovered, immediately: false, addressesOnly: true,
                              delays: Array(strandedResweepDelays.prefix(1)))
        }
    }

    private func runStrandedSweeps(
        transition: String, immediately: Bool, addressesOnly: Bool = false, delays resweeps: [Duration]? = nil
    ) {
        strandedSweeps?.cancel()
        let delays = (immediately ? [Duration.zero] : []) + (resweeps ?? strandedResweepDelays)
        strandedSweeps = Task { [weak self, sleep = strandedResweepSleep] in
            var waited = Duration.zero
            for (pass, delay) in delays.enumerated() {
                if delay > waited {
                    do {
                        try await sleep(delay - waited)
                    } catch {
                        // Cancelled: a newer VPN report owns the sweeps.
                        return
                    }
                    waited = delay
                }
                guard let self, !Task.isCancelled else { return }
                await self.sweepStrandedSockets(
                    transition: transition, pass: immediately ? pass : pass + 1, addressesOnly: addressesOnly
                )
            }
            guard let self, !Task.isCancelled else { return }
            self.strandedSweepsOwed = nil
        }
    }

    private func sweepStrandedSockets(transition: String, pass: Int, addressesOnly: Bool) async {
        let sockets = self.sockets
        // Off the owner and the concurrency pool, as the relay probe is: it checks every tracked socket's path with blocking calls.
        let found = await withCheckedContinuation { (continuation: CheckedContinuation<OutboundSocketRegistry.Stranded, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: sockets.findStranded(addressesOnly: addressesOnly))
            }
        }
        // Back on the owner: a flap or newer report that arrived during
        // the check cancelled this sweep, and its verdicts no longer hold.
        guard !Task.isCancelled else { return }
        let swept = sockets.close(found)
        guard pass == 0 || swept != OutboundSocketRegistry.Sweep() else { return }
        let event = RuntimeEvent(
            kind: .vpn, event: "vpn.tunnels_migrated",
            detail: "transition=\(transition) phase=\(addressesOnly ? "addresses" : "paths") pass=\(pass) upstream_closed=\(swept.upstream) direct_closed=\(swept.direct) unchecked=\(swept.unknown)"
        )
        eventLog.append(event)
        // A socket the check could not judge is left to its timeouts.
        logStore.log(swept.unknown > 0 ? .warning : .notice, "VPN tunnels migrated: \(event.detail ?? "")", category: .network)
    }

    /// Routing DIRECT after the probe: every remaining upstream channel goes.
    /// The proxies are behind the VPN, so they cannot answer. Routing via a
    /// still-reachable upstream (on-prem) keeps the rest.
    private func migrateUpstreamChannelsAfterVPNDisconnect(reason: VPNDisconnectReason, routesDirect: Bool, superseded: Bool) {
        guard !superseded else {
            let event = RuntimeEvent(
                kind: .vpn, event: "vpn.tunnels_migrated",
                detail: "transition=disconnected phase=routing reason=\(Self.label(reason)) skipped=superseded"
            )
            eventLog.append(event)
            logStore.log(.notice, "VPN tunnels migrated: \(event.detail ?? "")", category: .network)
            return
        }
        let upstream = routesDirect ? sockets.closeUpstream() : 0
        let event = RuntimeEvent(
            kind: .vpn, event: "vpn.tunnels_migrated",
            detail: "transition=disconnected phase=routing reason=\(Self.label(reason)) routing=\(routesDirect ? "direct" : "upstream") upstream_closed=\(upstream)"
        )
        eventLog.append(event)
        logStore.log(.notice, "VPN tunnels migrated: \(event.detail ?? "")", category: .network)
    }

    /// A disconnect while the listener was not running could not run its
    /// routing phase (#156); run it on the start probe's verdict, which the
    /// caller has just committed.
    private func applyDeferredDisconnectRouting() {
        guard disconnectRoutingPending else { return }
        disconnectRoutingPending = false
        guard case .disconnected(let reason)? = vpn.definite else { return }
        migrateUpstreamChannelsAfterVPNDisconnect(
            reason: reason, routesDirect: snapshot.directModeCause.routesClientTrafficDirectly, superseded: false
        )
    }

    private static func label(_ reason: VPNDisconnectReason) -> String {
        switch reason {
        case .userInitiated: return "user"
        case .networkLost: return "lost"
        case .unknown: return "unknown"
        }
    }

    /// A VPN coming up or going down for good changes the network the PAC was
    /// fetched and evaluated on (#96): the engine drops its answers, and the
    /// caller refetches with `refreshPACRouting(force: true)`, which ignores
    /// the failure backoff since the backoff was earned on the old network.
    /// A flap keeps the network and does neither. A material path change
    /// (`handleNetworkChange`) drops the answers but keeps the script, and
    /// its refetch honours the backoff.
    private func invalidatePACRoutes(reason: PACRouteInvalidationReason) {
        pacRoutingEngine?.invalidateRoutes(reason: reason)
    }

    /// Reconcile monitoring after a recovery probe, including a failed first
    /// probe while the VPN's routes are still settling. Failure must retain
    /// the fast retry cadence instead of leaving both monitors stopped.
    private func resumeConnectivityMonitoring(summary: UpstreamProbeSummary) {
        guard isProxyActive else { return }
        if summary.hasReachableUpstream {
            mutateSnapshot {
                $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                if $0.runtimeStatus.state != .running {
                    $0.runtimeStatus.state = .running
                }
            }
        }
        reconcileConnectivityMonitors(for: snapshot.directModeCause)
    }

    /// Whether `invalidateNetworkPath(path)` would act, so the host can withhold the trusted match before its transports
    /// reset opens decision 0058 item 12's window (decision 0061).
    package func networkPathChangeIsMaterial(_ path: NetworkPathState) -> Bool {
        guard let previous = networkPathSeen else { return true }
        return !path.changedFields(from: previous).isEmpty
    }

    /// Tier C leading edge (#198), for every path update as it arrives, before
    /// the burst it belongs to has settled. An update whose material fields
    /// differ from the newest one seen drops what the old path produced at
    /// once: the DoH transports are reset and the cached PAC answers dropped
    /// (`myIpAddress`, `dnsResolve` and `isInNet` may answer differently now,
    /// and an answer lives up to ten minutes, #34). Only the refresh waits for
    /// the burst to settle (`admitNetworkPath`, `handleNetworkChange`). When
    /// both waited, a path that kept changing kept the old answers in use for
    /// as long as it changed.
    ///
    /// Every material change invalidates, not only the first of a burst: an
    /// answer computed on an intermediate path is as stale as one from the
    /// path before the burst, and both actions are cheap. An update that
    /// changed nothing material does nothing, so the periodic no-op updates
    /// of #101 still reset nothing. The first path resets the transports and
    /// drops no answers, as it has nothing to compare with.
    ///
    /// Synchronous, so the host runs it in the turn the update arrives in.
    /// A path already seen does nothing, so a settled report repeats it
    /// safely. Returns whether it acted.
    @discardableResult
    package func invalidateNetworkPath(_ path: NetworkPathState) -> Bool {
        let previous = networkPathSeen
        networkPathSeen = path
        let fields = previous.map { path.changedFields(from: $0) } ?? []
        guard previous == nil || !fields.isEmpty else { return false }
        // Running or not: a forwarder started while the path is down must
        // refuse from its first lookup (#292).
        dnsForwarder.updateNetworkPath(satisfied: path.allowsDNSAttempts)
        let change = NetworkPathChange(path: path, previous: previous, changedFields: fields, unchangedBefore: 0)
        let resetsDNS = snapshot.dnsRunState == .running
        let dnsDecision = resetsDNS ? "reset" : "idle"
        let dropsRoutes = previous != nil
        // As the engine judges it: with no PAC routing there are no answers to drop.
        let pacRouting = pacRoutingEngine != nil && config.pacRoutingEnabled && !config.pacURL.isEmpty
        let routesDecision = !pacRouting ? "off" : dropsRoutes ? "dropped" : "kept"
        let tokens = ["dns=\(dnsDecision)", "pac_routes=\(routesDecision)", "changed=\(change.changedToken)"]
            + change.diffTokens + ["path=\(path.description)"]
        emitEvent(.health, "network.path_invalidated", detail: tokens.joined(separator: " "))
        let what = change.diffTokens.isEmpty ? "first path" : change.diffTokens.joined(separator: " ")
        logStore.log(
            .notice,
            "Network path moved (\(what)): DNS transports \(dnsDecision), PAC answers \(routesDecision); "
                + "the PAC refresh waits for the path to settle. Path: \(path.description)",
            category: .network
        )
        networkPathInvalidatedSinceSettle = true
        clearDirectPathCaches()
        if resetsDNS {
            resetDNSTransportsForRecovery(source: "network_change")
        }
        // The script is kept, so an unsatisfied path or a backed-off fetch
        // does not leave requests without PAC routes.
        if dropsRoutes {
            invalidatePACRoutes(reason: .networkChanged)
            networkTrustCoordinator.invalidateProbes()
        }
        return true
    }

    /// Tier C trailing edge: one settled path report, before its refresh. Runs the leading edge again (a no-op for a path the
    /// updates already carried), then takes what the burst left owed (`networkPathInvalidatedSinceSettle`) and clears it:
    ///
    /// - Retire DNS answers, direct origins and link-local failures learned during the burst, including writes still
    ///   pending (#200). Keep the transports established on the new path. Report the DNS count while it runs.
    /// - The report is admitted (`admitNetworkPath`) with the invalidation owed, so a burst that settles back on the path last acted
    ///   on (A, B, A) is still a change (`changed=returned`): its changes dropped the PAC answers and superseded any fetch, and only
    ///   the refresh fetches again. A report with nothing owed is admitted as before (#101).
    ///
    /// Returns the change to refresh on, for `handleNetworkChange(_:)`, or nil.
    package func settleNetworkPath(_ path: NetworkPathState) -> NetworkPathChange? {
        invalidateNetworkPath(path)
        let owed = networkPathInvalidatedSinceSettle
        networkPathInvalidatedSinceSettle = false
        if owed {
            clearDirectPathCaches()
            if let dropped = dnsForwarder.clearResponseCache(reason: "network_settled") {
                emitEvent(.health, "dns.response_cache_cleared", detail: "source=network_settled entries=\(dropped)")
            }
        }
        return admitNetworkPath(path, invalidatedSince: owed)
    }

    /// Tier C trailing edge: admission of a settled path report.
    /// `NWPathMonitor` reports updates in
    /// which nothing the proxy depends on moved; acting on each one reset the
    /// DoH transports (dropping in-flight queries) and refetched the PAC every
    /// ~75 s for hours (#101). Only an update whose material fields differ
    /// from the last one acted on is returned, for `handleNetworkChange(_:)`.
    /// The rest are counted and reported as a coalesced
    /// `network.path_unchanged`, with no PAC refetch; the leading edge
    /// (`invalidateNetworkPath`) reset nothing for them either.
    /// The host's request for the DNS entry is not gated by this: it goes out
    /// for every settled report (`NetworkPathReports` in PlatformMac).
    package func admitNetworkPath(_ path: NetworkPathState, invalidatedSince: Bool = false) -> NetworkPathChange? {
        switch networkPathTracker.admit(path, invalidatedSince: invalidatedSince) {
        case .changed(let change):
            return change
        case .unchanged(let count, let emit):
            guard emit else { return nil }
            let detail = "count=\(count) dns=kept pac=skipped path=\(path.description)"
            emitEvent(.health, "network.path_unchanged", detail: detail)
            logStore.log(
                .notice,
                "Network path update changed nothing material (\(count) since the last change); "
                    + "DNS transports kept, PAC not refetched. Path: \(path.description)",
                category: .network
            )
            return nil
        }
    }

    /// Takes `path` as a report that has already settled: its leading edge,
    /// then, if it changed since the last report acted on, the refresh.
    /// Returns whether it refreshed.
    @discardableResult
    package func handleNetworkPath(_ path: NetworkPathState) async -> Bool {
        guard let change = settleNetworkPath(path) else { return false }
        await handleNetworkChange(change)
        return true
    }

    /// Tier C network-change reaction, once a burst of path updates has
    /// settled: refresh PAC, log the new path. The DoH transports and the PAC
    /// answers were dropped as each change arrived (`invalidateNetworkPath`),
    /// so this resets nothing. Does NOT
    /// re-probe upstreams or flip direct mode — those are Tier B's
    /// (`handleVPNStateChange`) responsibility now. Splitting general network
    /// events from VPN events eliminates the historical per-`NWPathMonitor`-event
    /// upstream-reprobe storm (Wi-Fi roams, IPv6 RAs, captive-portal checks all
    /// triggered redundant 3-second probe cycles). See `docs/design-vpn-flap-resilience.md`.
    ///
    /// An unsatisfied path has nothing to fetch the PAC over. The fetch
    /// honours the engine's failure backoff. One `network.path_changed` event
    /// records which fields changed and the decision; the NOTICE line derives
    /// from it, so proxy.log says why.
    package func handleNetworkChange(_ change: NetworkPathChange) async {
        let pathSatisfied = change.path.satisfied
        let pacDecision = pathSatisfied ? "refresh" : "skipped_unsatisfied"
        let tokens = [
            "satisfied=\(pathSatisfied)", "pac=\(pacDecision)",
            "changed=\(change.changedToken)", "unchanged_before=\(change.unchangedBefore)",
        ] + change.diffTokens + ["path=\(change.path.description)"]
        emitEvent(.health, "network.path_changed", detail: tokens.joined(separator: " "))
        let what = change.returned ? "returned to the path before the burst"
            : change.diffTokens.isEmpty ? "first path" : change.diffTokens.joined(separator: " ")
        logStore.log(
            .notice,
            "Network path changed (\(what)): PAC \(pacDecision); "
                + "\(change.unchangedBefore) unchanged updates before it. Path: \(change.path.description)",
            category: .network
        )
        guard pathSatisfied else { return }
        await refreshPACRouting(force: true, honorBackoff: true)
    }

    private func startHealthLoop() {
        guard isProxyLive, snapshot.directModeCause.runsUpstreamHealthLoop else { return }
        // `HealthChecker.start` fires a check immediately. A loop that is
        // already running keeps its adaptive schedule; restarting it from a
        // failed-recovery path is what turned one failure into a ladder
        // every 1.5 s (see `RecoveryGate`).
        guard !healthChecker.isRunning else { return }
        // Each check applies its own result on the owner, judged by the
        // loop run and the routing generation it started under. One that
        // outlived its run (a stop, or a restart for new health settings)
        // belongs to a loop that no longer exists (#181); one that straddled
        // a VPN transition measured the old network, and the transition's
        // own probe decides routing (#155).
        healthChecker.start(interval: config.healthCheckIntervalSeconds) { [weak self] run in
            guard let self else {
                return .unhealthy(.unreachable(detail: "ProxyOrchestrator deallocated"), responseTimeMS: 0)
            }
            let generation = await self.routingGeneration
            let result = await self.localProxyServer.performHealthCheck()
            await self.applyHealthCheckResult(result, startedUnder: generation, run: run)
            return result
        } onResult: { _ in }
    }

    private func applyHealthCheckResult(_ result: HealthCheckResult, startedUnder generation: UInt64, run: HealthCheckRun) {
        let staleReason: String? = if !run.isCurrent {
            "restarted"
        } else if generation != routingGeneration {
            "routing_changed"
        } else {
            nil
        }
        if let staleReason {
            let event = RuntimeEvent(kind: .health, event: "health.result_superseded",
                                     detail: "reason=\(staleReason) healthy=\(result.healthy)")
            eventLog.append(event)
            logStore.log(.info, "Health check result dropped: \(event.detail ?? "")", category: .network)
            return
        }
        applyHealthCheckResult(result)
    }

    private func applyHealthCheckResult(_ result: HealthCheckResult) {
        guard snapshot.directModeCause.runsUpstreamHealthLoop else {
            let cause = snapshot.directModeCause
            mutateSnapshot {
                $0.runtimeStatus.state = .running
                $0.runtimeStatus.lastHealthSummary = cause.healthSummary
                if cause.routesClientTrafficDirectly {
                    $0.runtimeStatus.activeUpstream = "DIRECT"
                }
            }
            return
        }

        if result.healthy {
            recoveryGate.reset()
            credentialOutageReported = false
            mutateSnapshot {
                $0.runtimeStatus.lastHealthSummary = "\(result.summary) (\(result.responseTimeMS) ms)"
                $0.runtimeStatus.activeUpstream = result.activeUpstream ?? $0.runtimeStatus.activeUpstream
                if $0.runtimeStatus.state == .degraded || $0.runtimeStatus.state == .recovering {
                    $0.runtimeStatus.metrics.successfulRecoveries += 1
                }
                $0.runtimeStatus.state = .running
            }
            refreshUpstreamStatuses()
            return
        }

        mutateSnapshot {
            $0.runtimeStatus.lastHealthSummary = "\(result.summary) (\(result.responseTimeMS) ms)"
            $0.runtimeStatus.activeUpstream = result.activeUpstream ?? $0.runtimeStatus.activeUpstream
            if $0.runtimeStatus.state != .recovering {
                $0.runtimeStatus.state = .degraded
            }
        }
        refreshUpstreamStatuses()

        // The check did not run: a configured duration is one the runtime cannot hold. No upstream
        // answered, so the ladder would repeat the refusal, and the breaker is not fed by a check.
        // `config.duration_refused` (emitted by the pool) says why.
        if case .configurationRefused = result.failure {
            emitEvent(.config, "recovery.skipped", detail: "reason=configuration_refused summary=\(result.summary)")
            return
        }
        // A local limit refused the check's handshake: no upstream was asked.
        if case .localLimit = result.failure {
            emitEvent(.health, "recovery.skipped", detail: "reason=local_limit summary=\(result.summary)")
            return
        }

        // The ladder cannot supply a credential; report once and keep checking.
        if case .credentialUnavailable = result.failure {
            if !credentialOutageReported {
                credentialOutageReported = true
                emitEvent(.auth, "recovery.skipped", detail: "reason=credential_unavailable summary=\(result.summary)")
                logStore.log(.warning, "Upstream authentication has no usable credential; automatic recovery cannot supply one and is not attempted. Health checks continue and routing resumes once a ticket is available (kinit, or the Kerberos SSO extension). \(result.summary)", category: .network)
            }
            return
        }

        switch recoveryGate.begin() {
        case .alreadyRunning:
            emitEvent(.health, "recovery.suppressed", detail: "reason=in_flight summary=\(result.summary)")
            return
        case .coolingDown(let remaining):
            let seconds = Int(remaining.rounded(.up))
            emitEvent(.health, "recovery.suppressed", detail: "reason=cooldown remainingSeconds=\(seconds) summary=\(result.summary)")
            logStore.log(.debug, "Health check still failing (\(result.summary)); next recovery attempt in \(seconds)s.", category: .network)
            return
        case .run:
            break
        }

        // The ladder is admitted under this routing generation, lifecycle and listener stamp, all read in this turn. A VPN transition, a stop
        // or a start moves one of them, and the ladder then ends before its next step and publishes nothing.
        let generation = routingGeneration
        let lifecycle = lifecycleEpoch
        let stamp = localProxyServer.listenerStamp
        mutateSnapshot { $0.runtimeStatus.state = .recovering }
        Task {
            let outcome = await self.autoRecovery.recover(trigger: result.failure, since: stamp) {
                self.routingGeneration == generation && self.lifecycleEpoch == lifecycle
            }
            guard generation == self.routingGeneration, lifecycle == self.lifecycleEpoch else {
                // A VPN transition, stop or start ran during the ladder and owns the state now; its failure evidence is stale, so no cooldown
                // either. The state write only lands on `.recovering`, so a stopped or restarted runtime keeps its own state.
                self.recoveryGate.end(recovered: true)
                let cause = self.snapshot.directModeCause
                self.mutateSnapshot {
                    guard $0.runtimeStatus.state == .recovering else { return }
                    $0.runtimeStatus.state = cause.routesClientTrafficDirectly ? .running : .degraded
                }
                return
            }
            if outcome == .deferred {
                // A local limit stopped the ladder before any upstream answered: the next failed check may start one at once.
                self.recoveryGate.release()
                self.mutateSnapshot {
                    guard $0.runtimeStatus.state == .recovering else { return }
                    $0.runtimeStatus.state = .degraded
                }
                self.refreshUpstreamStatuses()
                return
            }
            let recovered = outcome == .recovered
            self.recoveryGate.end(recovered: recovered)
            if !recovered {
                let seconds = Int(self.recoveryGate.cooldown)
                self.emitEvent(.health, "recovery.cooldown_started", detail: "seconds=\(seconds)")
                self.logStore.log(.notice, "Automatic recovery paused for \(seconds)s; health checks continue.", category: .network)
            }
            if recovered {
                self.emitRecoveryOutcome(.recovered)
                self.mutateSnapshot {
                    $0.runtimeStatus.state = .running
                    $0.proxyError = nil
                }
                self.onEvent?(.proxyRecovered(activeUpstream: self.snapshot.runtimeStatus.activeUpstream))
            } else {
                guard let connSummary = await self.refreshConnectivityMode(lifecycle: lifecycle) else {
                    // A stop or start during the probe owns the state and the monitors: the ladder leaves both to it.
                    guard lifecycle == self.lifecycleEpoch else { return }
                    // A VPN report during the probe owns routing now; leave
                    // `.recovering` for the state its routing implies. The
                    // cooldown was earned on the old network: a failure on
                    // the new route must start the ladder at once.
                    self.recoveryGate.reset()
                    self.emitEvent(.health, "recovery.cooldown_cleared", detail: "reason=superseded")
                    self.logStore.log(.notice, "Automatic recovery cooldown cleared: a VPN transition superseded the exhausted ladder.", category: .network)
                    let cause = self.snapshot.directModeCause
                    self.mutateSnapshot {
                        guard $0.runtimeStatus.state == .recovering else { return }
                        $0.runtimeStatus.state = cause.routesClientTrafficDirectly ? .running : .degraded
                    }
                    return
                }
                if self.snapshot.directModeCause.isDirect {
                    let cause = self.snapshot.directModeCause
                    self.mutateSnapshot {
                        $0.runtimeStatus.state = cause.routesClientTrafficDirectly ? .running : .degraded
                        $0.runtimeStatus.lastHealthSummary = cause.healthSummary
                        if cause.routesClientTrafficDirectly {
                            $0.runtimeStatus.activeUpstream = "DIRECT"
                        } else {
                            $0.runtimeStatus.activeUpstream = connSummary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                        }
                    }
                    self.reconcileConnectivityMonitors(for: cause)
                    return
                } else if connSummary.hasReachableUpstream {
                    self.mutateSnapshot {
                        $0.runtimeStatus.activeUpstream = connSummary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                        $0.runtimeStatus.state = .running
                    }
                    self.startHealthLoop()
                    return
                }
                let summary = self.snapshot.runtimeStatus.lastHealthSummary
                let authenticationLikely = summary.localizedCaseInsensitiveContains("authentication")
                    || summary.localizedCaseInsensitiveContains("rejected")
                self.emitRecoveryOutcome(.failed(authenticationLikely: authenticationLikely))
                self.mutateSnapshot {
                    $0.runtimeStatus.state = .failed
                    if authenticationLikely {
                        $0.proxyError = "Authentication rejected — your password may have changed. Re-enter it in Settings."
                    }
                }
                self.onEvent?(.proxyRecoveryFailed(summary: summary, authenticationLikely: authenticationLikely))
            }
            self.refreshUpstreamStatuses()
        }
    }

    private func reconcileConnectivityMonitors(for cause: DirectModeCause) {
        if cause.runsUpstreamHealthLoop {
            startHealthLoop()
        } else {
            healthChecker.stop()
        }

        if cause.usesDirectReprobeTimer {
            startDirectModeReprobeTimer()
        } else {
            stopDirectModeReprobeTimer()
        }
    }

    /// Startup's probe: retried while VPN reports keep superseding it, then
    /// committed as the probe-less conservative cause, which the health
    /// loop or retry timer corrects once the reports settle.
    private func refreshConnectivityModeForStart() async -> UpstreamProbeSummary {
        if proxyAddresses.isStarting {
            if !startAwaitsProxyAddresses { emitEvent(.health, "connectivity.startup_deferred", detail: "reason=dns_starting") }
            startAwaitsProxyAddresses = true
            // Not the verdict of a VPN that is off: at the office the proxies are in reach without it, and only the probe can tell.
            var cause = deriveDirectModeCause(probeSummary: nil)
            if cause == .vpnDisconnected, !config.enabledUpstreams.isEmpty { cause = .none }
            setDirectMode(cause)
            refreshUpstreamStatuses()
            return UpstreamProbeSummary(results: [])
        }
        for _ in 0..<Self.startupProbeAttempts {
            if let summary = await refreshConnectivityMode() { return summary }
        }
        setDirectMode(deriveDirectModeCause(probeSummary: nil))
        refreshUpstreamStatuses()
        return UpstreamProbeSummary(results: [])
    }

    private static let startupProbeAttempts = 3

    /// Probe the upstreams and commit the direct-mode cause the result
    /// derives, unless a newer transition took over routing while the probe
    /// ran (#155). Then the result describes a network that is gone: it is
    /// dropped with `connectivity.probe_superseded` and `nil` is returned,
    /// and the caller leaves status, monitors and events to the newer owner.
    /// A result a later-started probe already overtook is dropped too, and
    /// the caller gets that probe's committed summary instead.
    ///
    /// `lifecycle`, when given, is the lifecycle a health continuation was
    /// admitted under. A stop or start admitted during the probe owns the
    /// status and the monitors, so the result is dropped the same way
    /// (`by=lifecycle`) and the caller marks nothing running and starts no
    /// monitor for a runtime that has since stopped.
    private func refreshConnectivityMode(lifecycle: Int? = nil) async -> UpstreamProbeSummary? {
        let generation = routingGeneration
        probeSerial &+= 1
        let serial = probeSerial
        let probedUnder = snapshot.vpnState
        let summary: UpstreamProbeSummary
        if let connectivityProbe {
            summary = await connectivityProbe(config.upstreams)
        } else {
            let prober = UpstreamProber(
            group: MultiThreadedEventLoopGroup.singleton, logger: logStore, proxyAddresses: proxyAddresses
        )
            summary = await prober.summarize(config.upstreams)
        }
        guard generation == routingGeneration else {
            reportSupersededProbe(by: "transition", probedUnder: probedUnder, summary: summary)
            return nil
        }
        if let lifecycle, lifecycle != lifecycleEpoch {
            reportSupersededProbe(by: "lifecycle", probedUnder: probedUnder, summary: summary)
            return nil
        }
        if let newer = committedProbe, newer.serial > serial {
            // Same network, fresher evidence already committed: answer with it.
            reportSupersededProbe(by: "newer_probe", probedUnder: probedUnder, summary: summary)
            return newer.summary
        }
        committedProbe = (serial, summary)
        setDirectMode(deriveDirectModeCause(probeSummary: summary))
        refreshUpstreamStatuses()
        return summary
    }

    private func reportSupersededProbe(by: String, probedUnder: VPNObservedState, summary: UpstreamProbeSummary) {
        let event = RuntimeEvent(
            kind: .health, event: "connectivity.probe_superseded",
            detail: "by=\(by) probed_vpn=\(probedUnder.eventLabel) current_vpn=\(snapshot.vpnState.eventLabel) reachable=\(summary.hasReachableUpstream)"
        )
        eventLog.append(event)
        logStore.log(.info, "Connectivity probe result dropped: \(event.detail ?? "")", category: .network)
    }

    /// Derive the effective `DirectModeCause` from the union of VPN state and
    /// upstream-probe results. VPN-driven causes win when present:
    ///
    ///   Last definite verdict   | Effective cause
    ///   ------------------------|---------------------------------------------
    ///   .reasserting            | .transientNetworkChange (silent grace window)
    ///   .disconnected(_)        | keep proxy routing if proxy-semantic probe succeeds;
    ///                           | otherwise .vpnDisconnected
    ///   .connected              | derive from proxy-semantic probe + config
    ///   none (cold start)       | keep proxy routing if proxy-semantic probe succeeds;
    ///                           | otherwise assume off-VPN/direct startup
    ///
    /// A blind reading (`.unknown` mid-session) leaves the last definite
    /// verdict in place, so routing holds through it (`VPNReactionHistory`).
    ///
    /// This avoids needing two parallel cause-priority systems. Call sites
    /// (`refreshConnectivityMode`, post-recovery reprobes in
    /// `handleVPNStateChange`) feed in their probe summary; callers that do not
    /// have one yet pass `nil` and get the conservative direct-mode answer.
    private func deriveDirectModeCause(probeSummary: UpstreamProbeSummary?) -> DirectModeCause {
        switch vpn.definite {
        case .reasserting?:
            return .transientNetworkChange
        case .disconnected?:
            if let summary = probeSummary, summary.hasReachableUpstream { return .none }
            return .vpnDisconnected
        case .connected?:
            if config.enabledUpstreams.isEmpty { return .noUpstreamsConfigured }
            if let summary = probeSummary, !summary.hasReachableUpstream { return .upstreamsUnreachable }
            return .none
        case nil:
            if config.enabledUpstreams.isEmpty { return .noUpstreamsConfigured }
            if let summary = probeSummary, !summary.hasReachableUpstream { return .vpnDisconnected }
            return .none
        }
    }

    /// Reprobe interval for *unexpected* direct mode (`.upstreamsUnreachable`).
    /// Fast cadence because something is genuinely wrong and we want to detect
    /// recovery quickly.
    nonisolated private static let directReprobeIntervalUnexpected: TimeInterval = 15

    /// Reprobe interval for *expected* direct mode (VPN off, no upstreams
    /// configured). Slow cadence because we're not waiting for "find a working
    /// upstream" — we're waiting for the user to plug VPN back in, which the
    /// `VPNStatusMonitor` will detect via SCDynamicStore and route through
    /// `handleVPNStateChange` long before this timer fires. This is just a
    /// belt-and-suspenders catchall.
    nonisolated private static let directReprobeIntervalExpected: TimeInterval = 60

    /// Pick the reprobe interval based on the current direct-mode cause.
    /// `cause.isExpected` covers VPN-off, no-upstreams, and the transient
    /// flap window; the unexpected case is `.upstreamsUnreachable` only.
    nonisolated package static func directReprobeInterval(for cause: DirectModeCause) -> TimeInterval {
        cause.isExpected ? Self.directReprobeIntervalExpected : Self.directReprobeIntervalUnexpected
    }

    private func startDirectModeReprobeTimer() {
        stopDirectModeReprobeTimer()
        guard isProxyLive else { return }
        let interval = reprobeInterval(snapshot.directModeCause)
        let scheduled = RuntimeEvent(kind: .health, event: "connectivity.reprobe_scheduled",
            detail: "cause=\(snapshot.directModeCause.rawValue) interval_seconds=\(Int(interval))")
        eventLog.append(scheduled)
        logStore.log(snapshot.directModeCause.isExpected ? .info : .notice,
                     "Connectivity retry scheduled: \(scheduled.detail ?? "")", category: .network)
        let generation = directModeReprobeGeneration
        // The tick hops to the owner and acts there under the generation it was armed with. One hop at a time: a tick while the last
        // one has not run yet adds nothing, so a stalled owner gathers no hops.
        let hopPending = NIOLockedValueBox(false)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { @Sendable [weak self] in
            guard hopPending.withLockedValue({ pending in defer { pending = true }; return !pending }) else { return }
            Task { @RuntimeActor [weak self] in
                hopPending.withLockedValue { $0 = false }
                self?.directModeReprobeTick(armedAs: generation)
            }
        }
        directModeReprobeTimer = timer
        timer.resume()
    }

    /// One tick of the reprobe timer armed under `generation`; a tick from a timer stopped or replaced since does nothing.
    private func directModeReprobeTick(armedAs generation: UInt64) {
        guard generation == directModeReprobeGeneration else { return }
        guard snapshot.directModeCause.usesDirectReprobeTimer, snapshot.runtimeStatus.state != .stopped else {
            stopDirectModeReprobeTimer()
            return
        }
        let lifecycle = lifecycleEpoch
        Task {
            let started = RuntimeEvent(kind: .health, event: "connectivity.reprobe_started",
                detail: "cause=\(self.snapshot.directModeCause.rawValue)")
            self.eventLog.append(started)
            self.logStore.log(.debug, "Connectivity retry started: \(started.detail ?? "")", category: .network)
            // nil: a VPN report, or a stop or start, during the probe owns routing or the runtime now.
            guard let summary = await self.refreshConnectivityMode(lifecycle: lifecycle) else { return }
            let completed = RuntimeEvent(kind: .health, event: "connectivity.reprobe_completed",
                detail: "reachable=\(summary.hasReachableUpstream) cause=\(self.snapshot.directModeCause.rawValue)")
            self.eventLog.append(completed)
            self.logStore.log(summary.hasReachableUpstream ? .notice : .debug,
                              "Connectivity retry completed: \(completed.detail ?? "")", category: .network)
            if !self.snapshot.directModeCause.isDirect, summary.hasReachableUpstream {
                self.logStore.log(.notice, "Upstreams reachable again — exiting direct mode.", category: .network)
                self.stopDirectModeReprobeTimer()
                self.mutateSnapshot {
                    $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                    $0.runtimeStatus.state = .running
                }
                self.startHealthLoop()
            }
        }
    }

    private func stopDirectModeReprobeTimer() {
        directModeReprobeTimer?.cancel()
        directModeReprobeTimer = nil
        directModeReprobeGeneration &+= 1
    }

    private static let errorRateWindow: TimeInterval = 5
    private static let errorRateThreshold = 20
    /// Quiet period after the alarm; without it the alarm re-arms as soon as
    /// the probe returns.
    package static let errorRateCooldown: TimeInterval = 30

    /// Counts a completed request. Every failure counts in the metrics; only
    /// one that implicates an upstream feeds the error-rate alarm (#100).
    package func recordRequestCompletion(_ outcome: RequestOutcome) {
        snapshot.runtimeStatus.metrics.requestsHandled += 1
        if !outcome.succeeded {
            snapshot.runtimeStatus.metrics.failedRequests += 1
            snapshot.runtimeStatus.metrics.lastFailure = .now
            refreshUpstreamStatuses()
        }
        emitSnapshotCoalesced()
        if outcome.implicatesUpstream {
            trackFailureForErrorRate()
        }
    }

    private func trackFailureForErrorRate() {
        let now = Date()
        recentFailureTimestamps.append(now)
        let cutoff = now.addingTimeInterval(-Self.errorRateWindow)
        recentFailureTimestamps.removeAll { $0 < cutoff }
        if let errorRateAlarmAt, now.timeIntervalSince(errorRateAlarmAt) < Self.errorRateCooldown {
            return
        }

        // Phase 2: skip the alarm entirely when we're in direct mode for an
        // *expected* reason (VPN off, no upstreams configured, transient flap).
        // In those states, request failures against corp-internal hosts are
        // expected and do not signal an upstream-pool problem. Only the
        // .upstreamsUnreachable cause and .none state warrant escalation.
        // The counter still tracks (useful for telemetry) but no warning fires
        // and no extra reprobe is triggered.
        let cause = snapshot.directModeCause
        let suppressForExpectedDirect = cause.isExpected
        guard recentFailureTimestamps.count >= Self.errorRateThreshold,
              !errorRateReprobeScheduled,
              !suppressForExpectedDirect,
              stopsInFlight == 0,
              snapshot.runtimeStatus.state != .stopped,
              snapshot.runtimeStatus.state != .starting else { return }

        errorRateReprobeScheduled = true
        errorRateAlarmAt = now
        let failureCount = recentFailureTimestamps.count
        // Spend the failures that raised the alarm.
        recentFailureTimestamps.removeAll()
        emitEvent(.health, "error_rate.alarm", detail: "failures=\(failureCount) windowSeconds=\(Int(Self.errorRateWindow))")
        logStore.log(.warning, "High error rate (\(failureCount) failures in \(Int(Self.errorRateWindow))s) — triggering upstream re-probe.", category: .network)

        let lifecycle = lifecycleEpoch
        Task {
            defer { self.errorRateReprobeScheduled = false }
            // nil: a VPN report, or a stop or start, during the probe owns routing or the runtime now.
            guard let summary = await self.refreshConnectivityMode(lifecycle: lifecycle) else { return }
            if self.snapshot.directModeCause.isDirect {
                let cause = self.snapshot.directModeCause
                self.mutateSnapshot {
                    $0.runtimeStatus.lastHealthSummary = cause.healthSummary
                    if cause.routesClientTrafficDirectly {
                        $0.runtimeStatus.activeUpstream = "DIRECT"
                    } else {
                        $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                    }
                }
                self.reconcileConnectivityMonitors(for: cause)
            } else if summary.hasReachableUpstream {
                self.stopDirectModeReprobeTimer()
                self.mutateSnapshot {
                    $0.runtimeStatus.activeUpstream = summary.bestReachableUpstream?.endpoint ?? $0.runtimeStatus.activeUpstream
                    if $0.runtimeStatus.state == .degraded || $0.runtimeStatus.state == .failed {
                        $0.runtimeStatus.state = .running
                    }
                }
                self.startHealthLoop()
            }
        }
    }

    /// Set direct-mode state. Updates the shared box (read by HTTPProxyHandler /
    /// SOCKS5Server on every request) and the snapshot (read by UI + NDJSON
    /// consumers) with the new cause. The "is in direct mode" boolean is derived
    /// from the cause via `cause.isDirect` everywhere it's needed; there is no
    /// duplicate stored field.
    private func setDirectMode(_ cause: DirectModeCause) {
        let prior = Self.publishDirectMode(cause, to: routingBox, stamping: routingTransitions)
        if prior.cause != cause {
            logDirectModeEntry(from: prior.cause, to: cause)
        }
        reportDoHRouteChange(from: prior)
        mutateSnapshot { $0.directModeCause = cause }
    }

    private func publishVPNVerdictForDNS(connected: Bool) {
        let prior = routingBox.withLockedValue { box in defer { box.vpnConnected = connected }; return box }
        reportDoHRouteChange(from: prior)
    }

    private func reportDoHRouteChange(from prior: PublishedRouting) {
        let current = routingBox.withLockedValue { $0 }
        guard prior.doHRoute != current.doHRoute else { return }
        emitEvent(
            .routing, "dns.doh_route_changed",
            detail: "route=\(current.doHRoute.rawValue) prior=\(prior.doHRoute.rawValue) vpn=\(current.vpnConnected ? "connected" : "not_connected") direct_mode=\(current.cause.rawValue)"
        )
        logStore.log(.info, "DNS: DoH lookups now use route \(current.doHRoute.rawValue) (was \(prior.doHRoute.rawValue)).", category: .network)
    }

    /// Publishes `cause` to the box NIO handlers read, and returns the
    /// routing it replaced. A change (entering direct mode, or upstreams
    /// recovering out of it) stamps `signal` first (#97): a handler reads
    /// the cause, then the signal, so a new cause it can see always comes
    /// with the stamp. The read and the write are separate because the
    /// orchestrator is the only writer and calls this on its owner.
    package static func publishDirectMode(
        _ cause: DirectModeCause,
        to box: NIOLockedValueBox<PublishedRouting>,
        stamping signal: RoutingTransitionSignal
    ) -> PublishedRouting {
        let prior = box.withLockedValue { $0 }
        if prior.cause != cause { signal.mark() }
        box.withLockedValue { $0.cause = cause }
        return prior
    }

    private func logDirectModeEntry(from prior: DirectModeCause, to cause: DirectModeCause) {
        guard !prior.isDirect, cause.isDirect, cause != .transientNetworkChange else { return }
        guard snapshot.runtimeStatus.state != .starting else { return }
        emitEvent(.routing, "direct_mode.entered", detail: "cause=\(cause.rawValue) prior=\(prior.rawValue)")
        logStore.log(.notice, "Entering direct mode (cause: \(cause.rawValue)).", category: .network)
    }

    private func refreshUpstreamStatuses() {
        mutateSnapshot {
            $0.upstreamStatuses = self.localProxyServer.upstreamStatuses()
        }
    }

    // MARK: - Transparent TCP Proxy

    /// Runs inside the DNS start effect for `epoch`. A stop admitted during it closes the listener and the relay once that effect ends, so
    /// a superseded start publishes nothing and starts no timer.
    private func startTransparentProxy(config: ProxyConfig, epoch: Int) async {
        let ip = config.transparentProxyIP
        let port = config.transparentProxyPort

        // Relay FIRST: the helper's relay start is also what creates the lo0
        // alias for the intercept IP, and binding the transparent-proxy
        // listener to that IP fails with EADDRNOTAVAIL until the alias
        // exists. The historical bind-then-relay order could never start
        // from a clean system — it only worked when an alias survived from a
        // previous run. The relay briefly forwards into a not-yet-listening
        // target port (connections get RST for a few ms); that beats the
        // permanent failure the other way around. Port 0 means "bind
        // ephemeral": point the relay at a provisional target so the alias
        // still gets created, then re-point it once the real port is known.
        let relayTarget = port != 0 ? port : 10443
        let relayStarted = await startTCPRelay(listenPort: 443, targetPort: relayTarget, host: ip)

        do {
            try await transparentProxy.start(host: ip, port: port)
        } catch {
            await withdrawIntercepts(host: ip, reason: "bind_failed", epoch: epoch, because: """
                the transparent proxy could not start on \(ip):\(port): \(error.displayDescription)
                """)
            return
        }

        if relayStarted, let boundPort = transparentProxy.listeningPort, boundPort != relayTarget,
           !(await startTCPRelay(listenPort: 443, targetPort: boundPort, host: ip)) {
            // The relay still points at the provisional port, which refuses.
            await withdrawIntercepts(host: ip, reason: "relay_not_moved", epoch: epoch, because: """
                the helper did not point the relay on \(ip):443 at port \(boundPort)
                """)
            return
        }

        // Clients connect to port 443, so without the helper's relay something else must accept there: this listener, if it is
        // configured on 443, or a relay the user runs. A host without a relay command writes no resolver files.
        if relayCommand != nil, !relayStarted, !(await relayAccepts(host: ip)) {
            await withdrawIntercepts(host: ip, reason: "relay_refused", epoch: epoch, because: """
                the helper did not start the relay on \(ip):443. Check that the helper is installed and up to date
                """)
            return
        }

        // Publish only after the bind succeeded. Hosts gate the intercept
        // resolver files on this: those files hand clients the intercept IP,
        // so writing them while nothing accepts there strands every
        // intercepted domain behind a refused connection.
        guard dnsLifecycle.isCurrent(epoch) else { return }
        mutateSnapshot {
            $0.bindings.transparentProxyHost = ip
            $0.bindings.transparentProxyPort = self.transparentProxy.listeningPort
        }
        startTransparentRelayTimer()
    }

    /// Turns intercepts off until the next DNS start, because intercepted clients would reach nothing at `host`. The names still ask the
    /// forwarder, which resolves them as if no rule matched where they may go direct and otherwise keeps them refused.
    private func withdrawIntercepts(host: String, reason: String, epoch: Int, because cause: String) async {
        // A start that failed or timed out here can still have landed in the helper.
        await stopTCPRelay()
        await transparentProxy.stop()
        guard dnsLifecycle.isCurrent(epoch) else { return }
        deadInterceptBox.withLockedValue { $0 = host }
        emitEvent(.health, "transparent_proxy.unavailable", detail: "host=\(host) reason=\(reason)")
        let message = "DNS intercept is off: \(cause). Stop and start DNS to try again."
        logStore.log(.warning, message, category: .proxy)
        mutateSnapshot {
            $0.bindings.interceptsWithdrawn = true
            $0.dnsError = $0.dnsError.map { "\($0) \(message)" } ?? message
        }
    }

    private func stopTransparentProxy() async {
        deadInterceptBox.withLockedValue { $0 = nil }
        stopTransparentRelayTimer()
        if tcpRelayActive { await stopTCPRelay() }
        await transparentProxy.stop()
        mutateSnapshot {
            $0.bindings.transparentProxyHost = nil
            $0.bindings.transparentProxyPort = nil
            $0.bindings.interceptsWithdrawn = false
        }
    }

    /// Returns true when the helper accepted the relay start (which also
    /// aliases the intercept IP onto lo0 — see `startTransparentProxy`).
    @discardableResult
    private func startTCPRelay(listenPort: Int, targetPort: Int, host: String) async -> Bool {
        // The kernel never names the concrete `HelperToolPrivilegeClient`
        // (it lives in `PlatformMac`, behind the import fence). The host's
        // `relayCommand` hands the command to its privilege client, and the
        // impl decides: the real helper socket handles the relay commands;
        // `AppleScriptPrivilegeClient` throws
        // `PrivilegeClientError.executionFailed("Relay commands require the
        // privileged helper")`, which we downgrade to an info log.
        guard let relayCommand else {
            logStore.log(
                .info,
                "TCP relay unavailable: no privileged helper configured.",
                category: .proxy
            )
            return false
        }
        // Advanced in the deciding turn, before the command is sent: a reassert that began before it is stale from here.
        tcpRelayGeneration &+= 1
        do {
            try await relayCommand(PrivilegedBatchStep(.startTCPRelay, [String(listenPort), String(targetPort), host]))
            tcpRelayActive = true
            logStore.log(
                .notice,
                "TCP relay started: \(host):\(listenPort) → :\(targetPort) via helper.",
                category: .proxy
            )
            return true
        } catch {
            logStore.log(
                .info,
                "TCP relay unavailable on \(host):\(listenPort): \(error.displayDescription)",
                category: .proxy
            )
            return false
        }
    }

    /// Best-effort: the AppleScript fallback cannot run the command and a
    /// missing helper is fine. Every caller runs inside a `dnsLifecycle`
    /// effect.
    private func stopTCPRelay() async {
        let wasActive = tcpRelayActive
        // Advanced whether or not the stop succeeds: the caller wants the
        // relay gone, so no reassert started before it may restart it.
        tcpRelayGeneration &+= 1
        do {
            try await relayCommand?(PrivilegedBatchStep(.stopTCPRelay, []))
            tcpRelayActive = false
            logStore.log(wasActive ? .notice : .debug, "TCP relay stopped.", category: .proxy)
        } catch {
            // The helper may still own the listener and the alias. The flag
            // stays so the next stop tries again; clearing
            // it here gated every later stop off while logging a stop that
            // never happened.
            logStore.log(
                wasActive ? .warning : .debug,
                "TCP relay stop failed: \(error.displayDescription)",
                category: .proxy
            )
        }
    }

    /// Every 30 s while a transparent proxy is published: probe the
    /// intercept address off the owner and re-issue the relay start
    /// if nothing accepts there. The helper relaunch after a crash is an
    /// amnesiac (see `TCPAcceptProbe`), and the start is idempotent in the
    /// helper (`TCPRelayPlan`), so a probe against a relay that is fine costs
    /// one refused connect and nothing else.
    ///
    /// Owned here rather than by the host's check of the DNS entry, which only
    /// runs when system DNS is managed. The transparent proxy is supported
    /// with resolver files alone, and that configuration had no probe at all.
    private func startTransparentRelayTimer() {
        stopTransparentRelayTimer()
        let generation = transparentRelayTimerGeneration
        // As the reprobe timer: one hop at a time to the owner, acting under the generation it was armed with.
        let hopPending = NIOLockedValueBox(false)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(
            deadline: .now() + Self.transparentRelayProbeInterval,
            repeating: Self.transparentRelayProbeInterval
        )
        timer.setEventHandler { @Sendable [weak self] in
            guard hopPending.withLockedValue({ pending in defer { pending = true }; return !pending }) else { return }
            Task { @RuntimeActor [weak self] in
                hopPending.withLockedValue { $0 = false }
                self?.transparentRelayTick(armedAs: generation)
            }
        }
        transparentRelayTimer = timer
        timer.resume()
    }

    /// One tick of the relay timer armed under `generation`; a tick from a timer stopped or replaced since does nothing.
    private func transparentRelayTick(armedAs generation: UInt64) {
        guard generation == transparentRelayTimerGeneration, tcpRelayActive,
              let host = snapshot.bindings.transparentProxyHost,
              let port = snapshot.bindings.transparentProxyPort else { return }
        beginTransparentRelayReassert(host: host, targetPort: port)
    }

    private func stopTransparentRelayTimer() {
        transparentRelayTimer?.cancel()
        transparentRelayTimer = nil
        transparentRelayTimerGeneration &+= 1
    }

    /// What a reassert captured in the turn it began. Its verdict applies only if nothing it captured has moved by the time it acts.
    private struct RelayReassertFence {
        /// The relay generation, which every relay start and stop advances.
        let generation: UInt64
        /// The DNS module's epoch, taken while a start was its latest operation. The reissue runs as an effect in the module's slot
        /// under it, so a DNS stop admitted since supersedes the reissue rather than being undone by it, as a restart is
        /// (`PhysicalLifecycle`).
        let epoch: Int
    }

    /// The timer's tick, now, for callers and tests that want the probe now
    /// rather than at the next 30 s.
    package func reassertTransparentRelay() async {
        guard tcpRelayActive,
              let host = snapshot.bindings.transparentProxyHost,
              let port = snapshot.bindings.transparentProxyPort else { return }
        await reassertTransparentRelay(host: host, targetPort: port)
    }

    /// The probe-and-restart step on its own, with the probe run inline, for
    /// the tests that cannot bind a transparent proxy.
    package func reassertTransparentRelay(host: String, targetPort: Int) async {
        guard let fence = beginRelayReassert() else { return }
        defer { endRelayReassert() }
        guard !relayAcceptProbe(host, 443) else { return }
        await reissueTransparentRelay(host: host, targetPort: targetPort, under: fence)
    }

    /// The timer's path. The fence is captured now, in the tick's own turn,
    /// together with the bindings it read: a stop that runs before the
    /// returned task starts, or while its probe is out, makes the verdict
    /// stale. Nil when no reassert begins.
    @discardableResult
    package func beginTransparentRelayReassert(host: String, targetPort: Int) -> Task<Void, Never>? {
        guard let fence = beginRelayReassert() else { return nil }
        return Task { [weak self] in
            await self?.probeAndReissueTransparentRelay(host: host, targetPort: targetPort, under: fence)
            self?.endRelayReassert()
        }
    }

    /// The probe's connect can sit out its timeout, so it runs off the
    /// owner, and a relay start or stop can land before it returns. The
    /// fence captured here decides whether its verdict still applies.
    package func reassertTransparentRelayOffMain(host: String, targetPort: Int) async {
        guard let fence = beginRelayReassert() else { return }
        defer { endRelayReassert() }
        await probeAndReissueTransparentRelay(host: host, targetPort: targetPort, under: fence)
    }

    /// Begins a reassert, or answers nil when none may: one is in flight already, so a tick taken meanwhile is dropped and the slot
    /// never holds more than one reassert waiting; or the DNS module's latest operation is a stop, so there is nothing to reassert.
    private func beginRelayReassert() -> RelayReassertFence? {
        guard !transparentRelayReassertInFlight, dnsLifecycle.admitsRunning else { return nil }
        transparentRelayReassertInFlight = true
        return RelayReassertFence(generation: tcpRelayGeneration, epoch: dnsLifecycle.epoch)
    }

    private func endRelayReassert() {
        transparentRelayReassertInFlight = false
    }

    private func probeAndReissueTransparentRelay(host: String, targetPort: Int, under fence: RelayReassertFence) async {
        guard !(await relayAccepts(host: host)) else { return }
        await reissueTransparentRelay(host: host, targetPort: targetPort, under: fence)
    }

    /// Whether anything accepts on the port intercepted clients connect to. Its connect can sit out a timeout, so it runs off the owner.
    private func relayAccepts(host: String) async -> Bool {
        let probe = relayAcceptProbe
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probe(host, 443))
            }
        }
    }

    /// The probe ran outside the slot, so a slow connect never holds up a stop's teardown. The reissue runs inside it: a DNS stop admitted
    /// since then supersedes it, and one admitted while it runs tears down after it and stops the relay it raised. Inside, the generation
    /// is checked again, for a relay start or stop that ran between, a restart's teardown included.
    private func reissueTransparentRelay(host: String, targetPort: Int, under fence: RelayReassertFence) async {
        let ran = await runInfallibleEffect(dnsLifecycle, epoch: fence.epoch, category: .proxy) {
            guard fence.generation == self.tcpRelayGeneration else {
                self.reportStaleRelayReassert(host: host, targetPort: targetPort)
                return
            }
            await self.restartTCPRelay(host: host, targetPort: targetPort)
        }
        if !ran { reportStaleRelayReassert(host: host, targetPort: targetPort) }
    }

    /// A start or stop ran, or DNS was stopped, while the probe was out. A
    /// stop means the relay is meant to be gone; a start already put up the
    /// relay the current bindings want. Either way the verdict is stale.
    private func reportStaleRelayReassert(host: String, targetPort: Int) {
        emitEvent(
            .health,
            "tcp_relay.reassert_superseded",
            detail: "host=\(host) target=\(targetPort) relay_active=\(tcpRelayActive)"
        )
        logStore.log(
            .info,
            "Dropped a stale TCP relay reassert for \(host):443: the relay was started or stopped, or DNS was stopped, while the probe ran.",
            category: .proxy
        )
    }

    private func restartTCPRelay(host: String, targetPort: Int) async {
        logStore.log(
            .warning,
            "Nothing accepts on \(host):443 — the helper's TCP relay is gone (helper restarted?). Re-issuing relay start.",
            category: .proxy
        )
        if await startTCPRelay(listenPort: 443, targetPort: targetPort, host: host) {
            emitEvent(.health, "tcp_relay.reasserted", detail: "host=\(host) target=\(targetPort)")
        } else {
            emitEvent(.health, "tcp_relay.unresponsive", detail: "host=\(host) target=\(targetPort)")
        }
    }

    /// Set of ports already claimed by other modules (proxy listener, SOCKS, DNS forwarder,
    /// resolver helper, transparent proxy). Tunnel local ports must not collide with these
    /// or we'll fight other listeners for the bind. Centralised so `startTunnels()` and
    /// `reconcileTunnels()` can't drift apart on which ports count as reserved.
    private static func reservedTunnelPorts(in config: ProxyConfig) -> Set<Int> {
        var reserved: Set<Int> = [config.localPort]
        if config.socksEnabled { reserved.insert(config.socksPort) }
        if config.dnsForwarderEnabled { reserved.insert(config.dnsForwarderPort) }
        reserved.insert(TunnelResolverPort.port)
        if config.transparentProxyEnabled { reserved.insert(config.transparentProxyPort) }
        return reserved
    }

    private func rejectTunnelReload(_ errors: [String]) {
        emitEvent(.config, "config.tunnels_reconcile_rejected", detail: "\(errors.count) validation error(s); existing bindings preserved")
        for message in errors {
            logStore.log(.error, message, category: .tunnel)
        }
        mutateSnapshot { $0.tunnelsError = "Tunnel reload rejected: " + errors.joined(separator: " ") }
    }

    private static func validateTunnelDefinitions(in config: ProxyConfig) -> [String] {
        let tunnels = config.tunnelDefinitions
        if let conflict = TunnelDefinition.identityConflict(in: tunnels) { return [conflict] }
        let reservedPorts = reservedTunnelPorts(in: config)
        var errors: [String] = []
        var seenLocalPorts: Set<Int> = []
        for tunnel in tunnels where tunnel.enabled {
            let label = tunnel.effectiveLabel
            // A proxied row whose host is not a host is refused alone when the tunnels bind (`tunnel.start_refused`).
            if !tunnel.proxiedRemoteHostIsNotAHost, tunnel.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("Tunnel \(label): remote host is empty.")
            }
            if tunnel.remotePort <= 0 || tunnel.remotePort > 65535 {
                errors.append("Tunnel \(label): remote port \(tunnel.remotePort) is invalid.")
            }
            if tunnel.localPort < 0 || tunnel.localPort > 65535 {
                errors.append("Tunnel \(label): local port \(tunnel.localPort) is invalid.")
            }
            if tunnel.localPort != 0 && reservedPorts.contains(tunnel.localPort) {
                errors.append("Tunnel \(label): local port \(tunnel.localPort) conflicts with another module (proxy, SOCKS, or DNS).")
            }
            if tunnel.localPort != 0 && seenLocalPorts.contains(tunnel.localPort) {
                errors.append("Tunnel \(label): duplicate local port \(tunnel.localPort).")
            }
            if tunnel.localPort != 0 {
                seenLocalPorts.insert(tunnel.localPort)
            }
        }
        return errors
    }

}

/// Thrown by the orchestrator's default `authenticatorProvider` when the caller
/// did not inject a concrete factory but an upstream proxy demanded auth.
///
/// Kernel-side intentionally: a caller that links `ProxyAuth` provides a real
/// factory at init; a caller that does not (tests, `pm-sim`) gets this error
/// only if a request actually trips a 407.
package struct ProxyAuthenticatorNotConfiguredError: Error, LocalizedError {
    package init() {}
    package var errorDescription: String? {
        "Upstream proxy requires authentication but no authenticator factory was configured on the orchestrator. Inject `authenticatorProvider:` (linking `ProxyAuth`) on `ProxyOrchestrator.init(...)`."
    }
}
