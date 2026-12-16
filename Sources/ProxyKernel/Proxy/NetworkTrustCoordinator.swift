// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// Decides whether the network the Mac is on is trusted to answer the proxies' names (decision 0058), and owns what
/// that decision waits on: the pinned HTTPS probes (item 9) and the trust prompt's one test query (item 11).
///
/// The inputs are the network's fingerprint, a configuration profile's entries, Cisco Secure Client's imported entries
/// and the user's own. Every input change re-evaluates. A new fingerprint is a network change: it clears the probe
/// outcomes, which hold for one network only, and the prompt's state.
@RuntimeActor
final class NetworkTrustCoordinator {
    /// What the forwarder reads on each lookup. Written only by `evaluate`.
    let stateBox = NIOLockedValueBox<NetworkTrustState>(.none)
    /// The forwarder's claim on the prompt's one test query per network change. Written by `evaluate`, a network change
    /// and the forwarder's claim.
    let suggestionGate = NIOLockedValueBox<TrustSuggestionGate>(TrustSuggestionGate())
    /// What the forwarder waits on while the match is withheld (decision 0061). Moved only by `withhold`, `restore` and
    /// the hold's expiry.
    let hold = NetworkTrustHold()

    /// The snapshot's view changed. Set once by the orchestrator.
    var onDisplayChange: (NetworkTrustDisplay) -> Void = { _ in }

    private let prober: any TrustedNetworkProbing
    private let eventLog: RuntimeEventLog
    private let logger: any LogSink
    private let holdWait: TimeAmount
    private let sleep: @Sendable (TimeAmount) async throws -> Void

    private(set) var network = NetworkFingerprint.none
    private(set) var managed = ManagedTrustedNetworks.none
    private(set) var imported = ImportedTrustedNetworks.none
    private var user: [TrustedNetwork] = []
    private var dismissed: [NetworkFingerprint] = []
    /// Outcomes on the current network only.
    private var probeOutcomes: [TrustedNetworkProbeKey: TrustedNetworkProbeOutcome] = [:]
    private var probesRunning: Set<TrustedNetworkProbeKey> = []
    /// Counts network changes, so a probe or a test query that finishes after one is dropped.
    private var networkGeneration = 0
    /// Counts network changes, path changes and wakes, so a probe that finishes after one is dropped.
    private var probeGeneration = 0
    /// The test query answered on the current network: the prompt is up until the network changes, it is trusted, or
    /// it is dismissed.
    private var suggestionRaised = false
    private var evaluation = NetworkTrustEvaluation.none
    private var display = NetworkTrustDisplay.none
    /// Why the match is withheld, and the entry it withheld, from the first `withhold` until `restore`.
    private var holdReason: VPNReconcileReason?
    private var holdNetwork = "none"
    private var holdExpiry: Task<Void, Never>?

    init(
        prober: any TrustedNetworkProbing, eventLog: RuntimeEventLog, logger: any LogSink,
        holdWait: TimeAmount = NetworkTrustHold.freshReadingWait,
        sleep: @escaping @Sendable (TimeAmount) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max(0, $0.nanoseconds))) }
    ) {
        self.prober = prober
        self.eventLog = eventLog
        self.logger = logger
        self.holdWait = holdWait
        self.sleep = sleep
    }

    var state: NetworkTrustState { stateBox.withLockedValue { $0 } }

    // MARK: - Inputs

    /// Returns whether the fingerprint changed. A change is a network change.
    @discardableResult
    func apply(network: NetworkFingerprint) -> Bool {
        guard network != self.network else { return false }
        self.network = network
        networkGeneration += 1
        probeGeneration += 1
        probeOutcomes = [:]
        probesRunning = []
        suggestionRaised = false
        suggestionGate.withLockedValue { $0 = TrustSuggestionGate(generation: networkGeneration) }
        evaluate()
        return true
    }

    @discardableResult
    func apply(managed: ManagedTrustedNetworks) -> Bool {
        guard managed != self.managed else { return false }
        self.managed = managed
        evaluate()
        return true
    }

    @discardableResult
    func apply(imported: ImportedTrustedNetworks) -> Bool {
        guard imported != self.imported else { return false }
        self.imported = imported
        evaluate()
        return true
    }

    /// The configuration's part: the user's entries and the prompt's dismissed list.
    func apply(user: [TrustedNetwork], dismissed: [NetworkFingerprint]) {
        guard user != self.user || dismissed != self.dismissed else { return }
        let dismissedNow = !self.dismissed.contains(where: network.isSameNetwork) && dismissed.contains(where: network.isSameNetwork)
        self.user = user
        self.dismissed = dismissed
        if dismissedNow, suggestionRaised {
            suggestionRaised = false
            reportSuggestion(outcome: "dismissed")
        }
        evaluate()
    }

    /// The path moved or the Mac woke. Another network can report the same fingerprint, so a pinned probe's pass no
    /// longer holds: the outcomes are dropped and the due probes run again before such an entry trusts.
    func invalidateProbes() {
        guard !probeOutcomes.isEmpty || !probesRunning.isEmpty else { return }
        probeGeneration += 1
        probeOutcomes = [:]
        probesRunning = []
        evaluate()
    }

    // MARK: - Hold (decision 0061)

    /// The Mac woke or the path moved, and a reading of the network's DNS was asked for. Until `restore`, the match is
    /// not used and the prompt sends no test query. Each call restarts the wait, so a path burst waits from its last change.
    func withhold(reason: VPNReconcileReason) {
        let generation = hold.withhold()
        if holdReason == nil {
            holdReason = reason
            holdNetwork = state.match?.network.eventName ?? "none"
            refreshSuggestionEligibility()
            reportHold("dns.network_trust_withheld", reason: reason, network: holdNetwork, level: .info,
                       what: "withheld until a fresh reading of this network's DNS lands")
        }
        let first = holdReason ?? reason, network = holdNetwork
        holdExpiry?.cancel()
        holdExpiry = Task.detached { [weak self, hold, sleep, holdWait] in
            do {
                try await sleep(holdWait)
            } catch {
                // Cancelled: a restore or a later withhold owns the hold now.
                return
            }
            guard hold.expire(generation) else { return }
            await self?.reportHoldExpired(reason: first, network: network)
        }
    }

    /// A reading of the network's DNS taken after the last `withhold` has been applied, so the match is the network's own.
    func restore() {
        guard let reason = holdReason else { return }
        holdReason = nil
        holdExpiry?.cancel()
        holdExpiry = nil
        refreshSuggestionEligibility()
        hold.open()
        reportHold("dns.network_trust_restored", reason: reason, network: state.match?.network.eventName ?? "none", level: .info,
                   what: "evaluated on a fresh reading of this network's DNS")
    }

    private func reportHoldExpired(reason: VPNReconcileReason, network: String) {
        let waited = holdWait.nanoseconds / 1_000_000
        reportHold(
            "dns.network_trust_hold_expired", reason: reason, network: network, level: .warning,
            what: "still withheld: no fresh reading of this network's DNS landed within \(waited) ms, "
                + "so lookups go on as on an untrusted network until one does",
            extra: " waited_ms=\(waited)"
        )
    }

    private func reportHold(
        _ event: String, reason: VPNReconcileReason, network: String, level: LogLevel, what: String, extra: String = ""
    ) {
        eventLog.append(RuntimeEvent(kind: .routing, event: event, detail: "reason=\(reason.rawValue) network=\(network)\(extra)"))
        logger.log(level, "DNS: the trusted-network match is \(what) (\(reason.rawValue)).", category: .network)
    }

    private func refreshSuggestionEligibility() {
        let eligibility = suggestionEligibility()
        suggestionGate.withLockedValue { $0.eligibility = eligibility }
    }

    // MARK: - Evaluation

    private func evaluate() {
        let entries = TrustedNetworks.effective(managed: managed, imported: imported, user: user)
        let keys = Set(entries.compactMap(\.probeKey))
        probeOutcomes = probeOutcomes.filter { keys.contains($0.key) }
        probesRunning.formIntersection(keys)
        evaluation = TrustedNetworks.evaluate(entries, network: network, probes: probeOutcomes)
        let state = NetworkTrustState(
            network: network, match: evaluation.match, managedDNSFirstAfterWake: managed.dnsFirstAfterWake
        )
        let previous = stateBox.withLockedValue { box -> NetworkTrustState in
            defer { box = state }
            return box
        }
        if evaluation.match != nil { suggestionRaised = false }
        let eligibility = suggestionEligibility()
        if suggestionRaised, case .suppressed = eligibility {
            // A profile that now forbids the user's entries withdraws an offer already shown: its Trust would save an
            // entry the runtime ignores.
            suggestionRaised = false
            reportSuggestion(outcome: "suppressed")
        }
        suggestionGate.withLockedValue { $0.eligibility = eligibility }
        let display = NetworkTrustDisplay(
            state, suggested: suggestionRaised, importedUnpinnedMatch: evaluation.importedUnpinnedMatch
        )
        if display != self.display {
            self.display = display
            onDisplayChange(display)
        }
        startProbes(evaluation.probesDue)
        guard previous.match != state.match else { return }
        let detail = "network=\(state.match?.network.eventName ?? "none") source=\(state.match?.source.rawValue ?? "none") "
            + "servers=\(network.servers.count) domains=\(network.domains.count)"
        eventLog.append(RuntimeEvent(kind: .routing, event: "dns.trusted_network_changed", detail: detail))
        logger.log(
            .notice,
            state.match.map { "DNS: this network is trusted as '\($0.network.name)' (\($0.source.rawValue)); the upstream proxies' "
                + "and the PAC file's names are asked of its DNS servers." }
                ?? "DNS: this network is not a trusted network; the upstream proxies' and the PAC file's names are never asked of its DNS servers.",
            category: .network
        )
    }

    /// Whether a refused credential host may send the prompt's test query now (decision 0058 item 11). Only on a
    /// network with a fingerprint that no entry trusts and none is still probing, outside a hold (decision 0061). The dismissed list and a profile that
    /// forbids the user's entries suppress it. The gate checks the refused name against the network's domains, unless
    /// Cisco Secure Client's unpinned entry already vouches for the network.
    private func suggestionEligibility() -> TrustSuggestionEligibility {
        guard holdReason == nil, evaluation.match == nil, evaluation.probesDue.isEmpty, !network.servers.isEmpty else {
            return .ineligible
        }
        if !managed.allowsUserEntries || dismissed.contains(where: network.isSameNetwork) { return .suppressed }
        return .eligible(network: network, vouched: evaluation.importedUnpinnedMatch)
    }

    // MARK: - Probes (item 9)

    private func startProbes(_ due: [SourcedTrustedNetwork]) {
        for entry in due {
            guard let key = entry.probeKey, !probesRunning.contains(key) else { continue }
            probesRunning.insert(key)
            let request = TrustedNetworkProbeRequest(probe: key.probe, resolvers: network.servers)
            let generation = probeGeneration
            let name = entry.network.eventName
            Task { [weak self, prober] in
                let outcome = await prober.probe(request)
                self?.finishProbe(key, outcome: outcome, name: name, generation: generation)
            }
        }
    }

    /// Holds the outcome for this network and re-evaluates. One that lands after a network change is dropped: the new
    /// network runs its own.
    private func finishProbe(_ key: TrustedNetworkProbeKey, outcome: TrustedNetworkProbeOutcome, name: String, generation: Int) {
        guard generation == probeGeneration, probesRunning.remove(key) != nil else { return }
        probeOutcomes[key] = outcome
        eventLog.append(RuntimeEvent(kind: .health, event: "network.trust_probe", detail: "network=\(name) outcome=\(outcome.rawValue)"))
        let what = switch outcome {
        case .passed: "it presented a pinned certificate"
        case .pinMismatch: "its certificate matches none of the pins, so the entry does not trust this network"
        case .unreachable: "it could not be reached through this network, so the entry does not trust this network"
        case .timeout: "it did not complete in time, so the entry does not trust this network"
        }
        logger.log(outcome == .passed ? .info : .warning, "Network: HTTPS probe for trusted network '\(name)': \(what).", category: .network)
        evaluate()
    }

    // MARK: - Prompt (item 11)

    /// The forwarder's test query ended. `knows` raises the prompt on the network it was sent on.
    func finishSuggestionTest(generation: Int, result: TrustSuggestionTestResult) {
        guard generation == networkGeneration else { return }
        switch result {
        case .suppressed:
            reportSuggestion(outcome: "suppressed")
        case .unrelated:
            reportSuggestion(outcome: "unrelated")
        case .noAnswer:
            reportSuggestion(outcome: "no_answer")
        case .knows:
            guard case .eligible = suggestionEligibility() else { return }
            suggestionRaised = true
            reportSuggestion(outcome: "shown")
            evaluate()
        }
    }

    private func reportSuggestion(outcome: String) {
        let detail = "servers=\(network.servers.count) domains=\(network.domains.count) "
            + "cisco=\(evaluation.importedUnpinnedMatch ? "matched" : "none") outcome=\(outcome)"
        eventLog.append(RuntimeEvent(kind: .routing, event: "dns.trusted_network_suggested", detail: detail))
        let what = switch outcome {
        case "shown": "its DNS server knows the proxies' names, so Conduit asks whether to trust it"
        case "no_answer": "its DNS server did not answer for the proxy's name, so Conduit does not offer to trust it"
        case "unrelated": "it names no DNS domain of the proxies' organization, so Conduit does not offer to trust it "
            + "(if it is your organization's own network, trust it under Settings > DNS > Trusted networks)"
        case "dismissed": "the offer to trust it was dismissed for good"
        default: "Conduit does not offer to trust it: it was dismissed before, or your organization does not allow your own trusted networks"
        }
        logger.log(.notice, "DNS: this network is not trusted; \(what).", category: .network)
    }
}

/// Whether the trust prompt's test query may run on the current network.
package enum TrustSuggestionEligibility: Hashable, Sendable {
    /// No fingerprint, a match, or a probe still running.
    case ineligible
    /// `vouched` when Cisco Secure Client's unpinned entry matches the network.
    case eligible(network: NetworkFingerprint, vouched: Bool)
    /// Dismissed for good, or the profile forbids the user's entries.
    case suppressed
}

/// What the forwarder may do when decision 0050 item 8 refuses a credential host.
package enum TrustSuggestionClaim: Hashable, Sendable {
    /// Send one test query to these servers' first and report it.
    case test(generation: Int, servers: [String])
    /// Report the suppression, once per network change.
    case suppressed(generation: Int)
    /// The network names no domain of the refused name's organization: no query. Reported once per network change, and
    /// the claim stays free for a refused name the network's domain does name.
    case unrelated(generation: Int)
    case none
}

/// How the test query ended, or that it was not sent.
package enum TrustSuggestionTestResult: Hashable, Sendable {
    /// NOERROR with at least one address. The answer itself is discarded.
    case knows
    case noAnswer
    case suppressed
    case unrelated
}

/// At most one test query, or one suppression report, per network change.
package struct TrustSuggestionGate: Hashable, Sendable {
    package var generation = 0
    package var eligibility = TrustSuggestionEligibility.ineligible
    package var claimed = false
    package var unrelatedReported = false

    package init(generation: Int = 0) {
        self.generation = generation
    }

    /// Takes this network change's one claim for the refused `name`, when there is one to take. An ineligible network
    /// takes nothing, so a refusal while a probe still runs leaves the claim for a later one.
    package mutating func claim(for name: String) -> TrustSuggestionClaim {
        guard !claimed else { return .none }
        switch eligibility {
        case .ineligible:
            return .none
        case .eligible(let network, let vouched):
            guard vouched || network.namesTheOrganization(of: name) else {
                guard !unrelatedReported else { return .none }
                unrelatedReported = true
                return .unrelated(generation: generation)
            }
            claimed = true
            return .test(generation: generation, servers: network.servers)
        case .suppressed:
            claimed = true
            return .suppressed(generation: generation)
        }
    }
}

/// The forwarder's side of the trust prompt.
package struct TrustSuggestionHooks: Sendable {
    package var claim: @Sendable (_ name: String) -> TrustSuggestionClaim
    package var report: @Sendable (_ generation: Int, _ result: TrustSuggestionTestResult) -> Void

    package init(
        claim: @escaping @Sendable (_ name: String) -> TrustSuggestionClaim,
        report: @escaping @Sendable (_ generation: Int, _ result: TrustSuggestionTestResult) -> Void
    ) {
        self.claim = claim
        self.report = report
    }
}

/// The probe an orchestrator runs when its host names none: every probe is unreachable, so an entry with a probe never
/// trusts. A host always names one.
package struct UnavailableTrustedNetworkProbe: TrustedNetworkProbing {
    package init() {}

    package func probe(_ request: TrustedNetworkProbeRequest) async -> TrustedNetworkProbeOutcome { .unreachable }
}
