// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import PlatformMac
import ProxyKernel

/// Split DNS follows the resolvers a connected VPN pushes (decision 0044, `docs/design-live-vpn-split-dns.md`).
///
/// The host owns the two inputs, the VPN gate and the pushed-resolver observer, and `LiveSplitDNSDetection`
/// decides from them with `LiveSplitDNSPolicy`. The host pushes only the detected rules; the orchestrator merges
/// them with the manual entries of its own config, so manual split DNS never depends on anything here.
extension RuntimeHost {
    /// Starts or stops the observer so that it runs exactly while the DNS forwarder is admitted to run and has not
    /// failed, and follows the pushed resolvers while `dns.followVPNResolvers` is on as well (decision 0059).
    /// Idempotent. It reads the admission, not `stopped`, because a restart for a DNS edit passes through `stopped`
    /// and must keep the observer and the held set. Stopping it, or stopping following, pushes an empty detected
    /// set, so the table holds the manual entries alone; only stopping it clears the network's servers.
    func reconcileSplitDNSDetection() {
        let observing = orchestrator.dnsForwarderAdmitted && orchestrator.snapshot.dnsRunState != .failed
        let followChanged = splitDNSDetection.follow(orchestrator.config.dns.followVPNResolvers)
        if observing != splitDNSDetectionRunning {
            splitDNSDetectionRunning = observing
            if observing {
                applyTrustedNetworkSources()
                splitDNSDetection.start()
                pushedResolverObserver.start()
                return
            }
            pushedResolverObserver.stop()
            splitDNSDetection.stop()
        } else if !followChanged {
            return
        }
        applyPendingSplitDNSDetection()
    }

    /// Applies the newest detected set and reports what the policy rejected or could not read, events first. The
    /// events describe the step from the set the orchestrator holds to this one, so a set that a burst of
    /// readings passed through and left is not reported.
    ///
    /// A set that needs a release first or lands mid-pass waits for the entry's pass, so the relay never lacks the tunnel. One that comes
    /// while another waits takes its place.
    func applyPendingSplitDNSDetection() {
        defer { requestDNSEntry(refresh: false) }
        applyTrustedNetworkSources()
        // Read before the take: every read up to this number delivered its reading before it was counted.
        let landed = networkReadsLanded.withLockedValue { $0 }
        let pending = splitDNSDetection.take()
        // A lookup the hold released routes on what this reading brought, pushed rules included, so it opens last, and
        // with a set held for the entry's pass, only once that pass applies it.
        defer {
            if let mark = networkTrustHoldMark.withLockedValue({ $0 }), landed > mark {
                if dnsEntryHeldSet != nil {
                    networkTrustOpensWithHeldSet = mark
                } else {
                    openNetworkTrust()
                }
            }
        }
        if let pending { applyNetworkResolver(pending.network) }
        guard let pending else { return }
        // Not following, the observer reads only the network's DNS, so its failures are not split DNS's.
        for change in pending.store {
            switch change {
            case .failed(let failure, let attempt):
                let event = pending.following ? "dns.split_detection_failed" : "dns.network_reading_failed"
                record(
                    RuntimeEvent(kind: .health, event: event, detail: "reason=\(failure.rawValue) attempt=\(attempt)"),
                    level: .warning
                )
            case .recovered(let attempts):
                let event = pending.following ? "dns.split_detection_recovered" : "dns.network_reading_recovered"
                record(RuntimeEvent(kind: .health, event: event, detail: "attempts=\(attempts)"), level: .notice)
            }
        }
        reportIgnoredResolvers(pending.ignored)
        guard let set = pending.set else { return }
        if dnsEntryRunning || dnsEntryHeldSet != nil || dnsEntryReleases(before: set) {
            dnsEntryHeldSet = set
            return
        }
        applyDetectedSet(set)
    }

    /// Opens the hold a held set kept, once that set is applied, unless a newer hold began meanwhile.
    func openNetworkTrustWithTheHeldSet() {
        guard let mark = networkTrustOpensWithHeldSet else { return }
        networkTrustOpensWithHeldSet = nil
        if networkTrustHoldMark.withLockedValue({ $0 }) == mark { openNetworkTrust() }
    }

    private func openNetworkTrust() {
        networkTrustHoldMark.withLockedValue { $0 = nil }
        orchestrator.restoreNetworkTrust()
    }

    /// Decision 0061: withholds the trusted-network match until a reading of the network's DNS that begins after this
    /// lands, and asks the observer for one. While the observer is stopped it holds nothing: there is no network to
    /// trust, and its start reads the store afresh.
    func withholdNetworkTrust(_ reason: VPNReconcileReason) {
        if splitDNSDetectionRunning {
            networkTrustHoldMark.withLockedValue { $0 = pushedResolverObserver.readsBegun }
            orchestrator.withholdNetworkTrust(reason)
        }
        pushedResolverObserver.requestReconcile(reason)
    }

    /// A read ended. While a hold waits, applies what it read, which ends the hold when the read began after it.
    func networkReadLanded() {
        guard networkTrustHoldMark.withLockedValue({ $0 }) != nil else { return }
        applyPendingSplitDNSDetection()
    }

    /// Reads the configuration profile's trusted networks and Cisco Secure Client's again (decision 0058), at the
    /// observer's start, with each network reading and when the import setting changes, and reports a change with
    /// counts only.
    func applyTrustedNetworkSources() {
        let managed = ManagedTrustedNetworksReader.read(managedPreferences)
        if orchestrator.applyManagedTrustedNetworks(managed) {
            let detail = "count=\(managed.entries.count) dropped=\(managed.dropped) "
                + "user_entries=\(managed.allowsUserEntries ? "allowed" : "ignored")"
            record(
                RuntimeEvent(kind: .config, event: "config.managed_trusted_networks", detail: detail),
                level: managed.dropped > 0 ? .warning : .notice
            )
        }
        // The profile's `ImportCiscoTrustedNetworks` wins over the setting. Off, no file is read.
        let imports = managed.importsCisco ?? orchestrator.config.dns.importCiscoTrustedNetworks
        let imported = imports ? ciscoImport.refresh(from: ciscoProfiles) : .none
        if orchestrator.applyImportedTrustedNetworks(imported) {
            let detail = "profiles=\(imported.profiles) entries=\(imported.entries.count) dropped=\(imported.dropped) "
                + "dropped_values=\(imported.droppedValues)"
            let lossy = imported.dropped > 0 || imported.droppedValues > 0
            record(
                RuntimeEvent(kind: .config, event: "config.cisco_trusted_networks", detail: detail),
                level: lossy ? .warning : .notice
            )
            if lossy, let problem = imported.firstProblem {
                logger.log(.warning, "Cisco Secure Client import left something out: \(problem).", category: .network)
            }
        }
    }

    /// Reports counts only, never the addresses.
    private func applyNetworkResolver(_ network: NetworkResolver?) {
        guard orchestrator.applyNetworkFingerprint(network?.fingerprint ?? .none) else { return }
        let detail = network.map {
            "interface=\($0.interface) servers=\($0.servers.count) domains=\($0.domains.count) skipped=\($0.skipped)"
        } ?? "interface=none servers=0 domains=0 skipped=0"
        record(RuntimeEvent(kind: .health, event: "dns.network_resolver_changed", detail: detail), level: .notice)
    }

    func applyDetectedSet(_ set: LiveSplitDNSDetection.DetectedSet) {
        reportDetectedSplitDNS(before: orchestrator.snapshot.detectedSplitDNS, after: set.display)
        orchestrator.applyDetectedSplitDNSRules(set.rules, display: set.display, reason: set.reason)
    }

    /// One `dns.split_detected` per resolver that entered or left the set in use, and one per resolver in it when
    /// the set went from in use to held or back. Idle rows are not in use, so a change among them reports nothing.
    private func reportDetectedSplitDNS(before: DetectedSplitDNSDisplay, after: DetectedSplitDNSDisplay) {
        func inUse(_ display: DetectedSplitDNSDisplay) -> [DetectedSplitDNSDisplay.Row] {
            display.state == .idle ? [] : display.rows
        }
        let was = inUse(before), now = inUse(after)
        let restated = before.state != after.state && before.state != .idle
        for row in was where !now.contains(row) {
            recordDetected(row, outcome: "cleared")
        }
        for row in now where restated || !was.contains(row) {
            recordDetected(row, outcome: after.state == .held ? "held" : "applied")
        }
    }

    private func recordDetected(_ row: DetectedSplitDNSDisplay.Row, outcome: String) {
        let domains = row.domains.joined(separator: ",")
        let detail = "interface=\(row.interface) domains=\(domains) servers=\(row.servers.count) outcome=\(outcome)"
        record(RuntimeEvent(kind: .health, event: "dns.split_detected", detail: detail), level: .notice)
    }

    /// In a fixed order, since a set has none. The dropped value is left out: an invalid domain is whatever text
    /// the store held.
    private func reportIgnoredResolvers(_ rejections: Set<PushedResolverRejection>) {
        let details = rejections.map {
            "service=\($0.serviceID) interface=\($0.interface ?? "none") reason=\($0.reason.rawValue)"
        }
        for detail in details.sorted() {
            record(RuntimeEvent(kind: .health, event: "dns.split_resolver_ignored", detail: detail), level: .info)
        }
    }

    private func record(_ event: RuntimeEvent, level: LogLevel) {
        orchestrator.eventLog.append(event)
        logger.log(level, "Split DNS: \(event.event) \(event.detail ?? "")", category: .network)
    }
}
