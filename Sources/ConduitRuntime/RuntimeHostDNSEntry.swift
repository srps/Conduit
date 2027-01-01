// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import PlatformMac
import ProxyKernel

/// How the host keeps the Mac's DNS on Conduit (decision 0082): it asks the helper for the entry, asks again whenever something the entry
/// depends on changes, and at least every `dnsEntryCheckInterval`.
extension RuntimeHost {
    /// A DNS Start, or **Manage system DNS** going on over a running forwarder. Returns once the helper has answered, unless a pass was
    /// already out.
    func serveSystemDNS() async {
        setDNSServing(.entry)
        replacedDNSDue = true
        await runDNSEntry(refresh: true)
    }

    /// Ends what DNS asks of the helper: a Stop, a switch-off, or a Start whose forwarder did not come up. Services an older version left on
    /// 127.0.0.1 are put back first, while the relay still answers them. One that cannot be put back keeps the relay, when the forwarder
    /// `keepsServing` (0053). `stands` is checked before each step after a suspension: a newer owner of DNS asks for what it wants itself.
    func endSystemDNS(operation: String, keepsServing: Bool, stands: () -> Bool = { true }) async -> SystemDNSTeardownRestore {
        setDNSServing(.ending)
        let restoration = await restoreReplacedDNS()
        guard stands() else { return .notRestored }
        if keepsServing, case .remaining(let reason, let services) = restoration, services != 0 {
            keptServing(operation: operation, reason: reason, loopbackServices: services)
            setDNSServing(.relay)
            await runDNSEntry(refresh: true)
            return .relayKept
        }
        setDNSServing(.off)
        let ended = await dnsEntry.stop(leftover: restoration != .nothingRecorded)
        if quit == nil {
            scheduleDNSEntryCheck() // Drops one a pass that ran beside the stop left.
            if dnsEntryHeldSet != nil { requestDNSEntry(refresh: false) } // It waited for this answer, and nothing else is due.
        }
        return ended && restoration.isComplete ? .restored : .notRestored
    }

    private func setDNSServing(_ serving: DNSServing) {
        dnsServing = serving
        proxyLookupOpening?.cancel()
        proxyLookupOpening = nil
        if serving == .entry { proxyLookupClosed = false }
        if proxyLookupClosed {
            // `endProxyLookupStop` opens it.
        } else if serving == .entry, orchestrator.proxyAddresses.isStarting {
            openProxyLookupOnceTheNetworkIsRead()
        } else {
            orchestrator.setLooksUpProxyAddresses(serving == .entry)
        }
        replacedDNSDue = false
        dnsEntryCheck?.cancel()
        dnsEntryCheck = nil
        watchDNSEntryGap()
    }

    /// Before the proxy starts: whether `start` goes on to DNS that serves the Mac, in which case no proxy's name is looked up until
    /// then. Returns what `endProxyLookupStart` takes, nil when there is nothing to end.
    func beginProxyLookupStart(_ start: RuntimeLifecycleEffect) -> UInt64? {
        let intent = workflow.dnsIntent
        let startsDNS = start.active.contains(.dns) || (start.actions.dns == .conditionalActivation && intent.configured && !intent.fenced)
        guard startsDNS, dnsServing != .entry, platformConfig.manageSystemDNS, heldRuntimeConfig.dnsForwarderEnabled else { return nil }
        proxyLookupClosed = false
        orchestrator.setLooksUpProxyAddresses(false)
        proxyLookupStart = (proxyLookupStart.serial &+ 1, networkReadsLanded.withLockedValue { $0 })
        orchestrator.expectProxyAddresses()
        return proxyLookupStart.serial
    }

    /// The start is over, however it ended. DNS that does not serve leaves the proxies' names to macOS, as without **Manage system DNS**.
    /// A DNS operation still in flight, this start's own teardown or another Start that got to DNS first, decides before that.
    func endProxyLookupStart(_ serial: UInt64?) {
        guard let serial else { return }
        Task { [weak self] in
            while let self, serial == proxyLookupStart.serial, dnsServing != .entry, !lanes.dns.isIdle {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
            }
            guard let self, serial == proxyLookupStart.serial, dnsServing != .entry, !proxyLookupClosed,
                  orchestrator.proxyAddresses.isStarting else { return }
            orchestrator.setLooksUpProxyAddresses(false)
        }
    }

    /// Before a Stop of DNS and the proxy, which takes DNS down first. Returns what `endProxyLookupStop` takes.
    func beginProxyLookupStop() -> UInt64 {
        proxyLookupStart.serial &+= 1
        proxyLookupOpening?.cancel()
        proxyLookupOpening = nil
        proxyLookupClosed = true
        orchestrator.closeProxyAddresses()
        return proxyLookupStart.serial
    }

    func endProxyLookupStop(_ serial: UInt64) {
        guard serial == proxyLookupStart.serial, proxyLookupClosed else { return }
        proxyLookupClosed = false
        orchestrator.setLooksUpProxyAddresses(false)
    }

    /// The first reading brings the servers of a VPN and of a trusted network. A lookup before it would go to DNS over HTTPS, which can
    /// stay silent on a VPN for as long as the lookup may take.
    private func openProxyLookupOnceTheNetworkIsRead() {
        let readsBefore = proxyLookupStart.readsBefore
        proxyLookupOpening = Task { [weak self] in
            let deadline = ContinuousClock.now + Self.firstNetworkReading
            while let self, ContinuousClock.now < deadline {
                if networkReadsLanded.withLockedValue({ $0 }) > readsBefore {
                    applyPendingSplitDNSDetection()
                    if dnsEntryHeldSet == nil { break }
                }
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return } // DNS changed again, and says who answers itself.
            }
            guard let self, !Task.isCancelled else { return }
            proxyLookupOpening = nil
            orchestrator.setLooksUpProxyAddresses(dnsServing == .entry)
        }
    }

    private static let firstNetworkReading: Duration = .seconds(1)

    /// Asks for a pass in its own delivery, so a caller in a synchronous turn never waits on the helper. `refresh` asks the helper even when
    /// nothing Conduit knows of has changed.
    func requestDNSEntry(refresh: Bool) {
        guard dnsServing != .off || dnsEntryHeldSet != nil else { return }
        deliveries.deliver { [weak self] in await self?.runDNSEntry(refresh: refresh) }
    }

    /// The entry came or went in the store. A helper that died took it along, so its return is asked for at once.
    func dnsEntrySeen(_ present: Bool) async {
        watchDNSEntryGap()
        guard dnsServing == .entry, present != dnsEntry.state.isPublished else { return }
        await runDNSEntry(refresh: true)
    }

    /// One pass at a time; a held set whose release fails twice waits for the next request, so a failing helper never spins.
    func runDNSEntry(refresh: Bool) async {
        dnsEntryWanted = true
        dnsEntryRefresh = dnsEntryRefresh || refresh
        guard !dnsEntryRunning else { return }
        dnsEntryRunning = true
        defer { dnsEntryRunning = false }
        var asked = false
        var heldBack: LiveSplitDNSDetection.DetectedSet?
        while dnsEntryWanted {
            let refresh = dnsEntryRefresh
            dnsEntryWanted = false
            dnsEntryRefresh = false
            if dnsServing == .off, refresh, dnsEntry.asked != nil {
                asked = true
                await dnsEntry.stop()
            }
            if let ask = DNSEntryPolicy.ask(dnsEntryInputs()), refresh || dnsEntry.needs(ask) {
                asked = true
                await dnsEntry.send(ask)
                await putReplacedDNSBack()
            }
            if let held = dnsEntryHeldSet {
                if dnsEntryReleases(before: held) {
                    guard heldBack != held else { break }
                    heldBack = held
                    dnsEntryWanted = true
                    continue
                }
                heldBack = nil
                dnsEntryHeldSet = nil
                applyDetectedSet(held)
                openNetworkTrustWithTheHeldSet()
                dnsEntryWanted = true
            }
        }
        if asked || (dnsEntryCheck == nil && dnsServing != .off) { scheduleDNSEntryCheck() }
    }

    /// The next look at the entry: `dnsEntryCheckInterval` after an answer, and sooner after a failure, doubling up to it. A stop the helper
    /// did not confirm is tried again the same way: with the forwarder still answering, the entry would stay.
    private func scheduleDNSEntryCheck() {
        dnsEntryCheck?.cancel()
        dnsEntryCheck = nil
        guard dnsServing != .off || dnsEntry.asked != nil else { return }
        let failures = dnsEntry.consecutiveFailures
        let delay = failures == 0 ? dnsEntryCheckInterval
            : min(dnsEntryCheckInterval, dnsEntryCheckInterval / Self.dnsEntryFirstRetryFraction * (1 << min(failures - 1, 8)))
        dnsEntryCheck = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return } // Cancelled by a newer check, or by a Stop.
            await self?.runDNSEntry(refresh: true)
        }
    }

    /// The first retry waits this part of the interval: 2 s of 30 s.
    private static let dnsEntryFirstRetryFraction = 15

    /// Once after each DNS Start, when the helper has answered: DNS works through the entry or without it, so the DNS servers an older
    /// version replaced can go back. An older helper, which has no entry, keeps its relay only for services still on it.
    private func putReplacedDNSBack() async {
        guard dnsServing == .entry, dnsEntry.state.isAnswer else { return }
        if replacedDNSDue {
            replacedDNSDue = false
            let restoration = await restoreReplacedDNS(lookingForUnrecorded: true)
            guard dnsServing == .entry else { return }
            switch restoration {
            case .nothingRecorded: replacedDNSOnRelay = nil
            case .restored: replacedDNSOnRelay = false
            case .remaining(_, let services): replacedDNSOnRelay = services != 0
            }
        }
        guard dnsEntry.state == .helperOutdated, let onRelay = replacedDNSOnRelay else { return }
        if !onRelay { replacedDNSOnRelay = nil }
        await dnsEntry.setOutdatedRelay(port: onRelay ? orchestrator.snapshot.bindings.dnsPort : nil)
    }

    /// Runs the restore, and names each service it leaves on 127.0.0.1 with no record: it may be the user's own resolver. Without any record
    /// it reads the settings only when `lookingForUnrecorded`.
    private func restoreReplacedDNS(lookingForUnrecorded: Bool = false) async -> ReplacedDNSSettings.Restoration {
        let replaced = replacedDNS, logger = self.logger
        let (restoration, reading) = await platformWork.run { () -> (ReplacedDNSSettings.Restoration, SystemDNSReleaseReading) in
            let restoration = replaced.restore(logger: logger)
            let reads = restoration != .nothingRecorded || lookingForUnrecorded
            return (restoration, reads ? replaced.releaseReading() : .released)
        }
        if restoration.isComplete { surfaceWritten(.systemDNS) }
        switch reading {
        case .released: break
        case .remaining(_, let residue): reportResidue(residue)
        case .unreadable(let reason):
            // After a failed restore the settings were unreadable for it too, and it said so.
            guard restoration.isComplete else { break }
            recordLifecycle(RuntimeEvent(kind: .config, event: "platform.location_failed", detail: "operation=inspect reason=\(reason)"),
                            level: .warning)
        }
        return restoration
    }

    func dnsEntryInputs() -> DNSEntryInputs {
        var inUse = Set(orchestrator.detectedSplitDNSRules.flatMap(\.servers))
        if let held = dnsEntryHeldSet {
            inUse.formIntersection(held.rules.flatMap(\.servers))
        }
        let snapshot = orchestrator.snapshot
        return DNSEntryInputs(
            serving: dnsServing,
            forwarderPort: snapshot.dnsRunState == .running ? snapshot.bindings.dnsPort : nil,
            entriesWanted: splitDNSGate.entriesWanted,
            reading: splitDNSDetection.followedReading,
            serversInUse: inUse
        )
    }

    /// Whether the helper may hold the entry for a tunnel that `set` stops serving: it must let go first, so no internal name reaches
    /// Conduit after its servers left. With nothing to ask, in a Stop or a restart of the forwarder, that waits for the Stop's answer or for
    /// the next request, as long as the forwarder may answer lookups.
    func dnsEntryReleases(before set: LiveSplitDNSDetection.DetectedSet) -> Bool {
        guard dnsEntry.heldTunnel != .nothing else { return false }
        var inputs = dnsEntryInputs()
        inputs.serversInUse = Set(set.rules.flatMap(\.servers))
        guard let ask = DNSEntryPolicy.ask(inputs) else {
            return orchestrator.dnsForwarderAdmitted && orchestrator.snapshot.dnsRunState != .failed
        }
        return dnsEntry.heldTunnel != .init(ask.tunnel)
    }

    package nonisolated static let networkAnswersNotice = "The Mac uses the network's DNS. Conduit still checks its proxies' addresses itself."

    /// Whether the network's own DNS answers the Mac although Conduit wants the entry. A VPN's own DNS coming first is not that.
    private var networkAnswersForTheMac: Bool {
        guard dnsServing == .entry else { return false }
        return switch dnsEntry.state {
        case .withheld(.publishCollision): true // The entry in the store is another program's.
        case _ where dnsEntryLastSeen.withLockedValue { $0 }: false
        case .published, .relayOnly, .withheld(.vpnChanged), .withheld(.vpnUnreadable): false
        case .idle, .withheld, .helperMissing, .helperOutdated, .helperRefused, .failed: true
        }
    }

    /// Tells of a gap once it has lasted `dnsEntryGapNotice`, and not again until the entry was back (decision 0085 item 8).
    func watchDNSEntryGap() {
        if dnsServing != .entry || dnsEntry.state.isPublished { dnsEntryGapTold = false }
        guard networkAnswersForTheMac, quit == nil else { return endDNSEntryGapCheck() }
        guard !dnsEntryGapTold, dnsEntryGapCheck == nil else { return }
        dnsEntryGapCheck = Task { [weak self, dnsEntryGapNotice] in
            do { try await Task.sleep(for: dnsEntryGapNotice) } catch { return } // The entry came back, or is no longer wanted.
            guard let self, !Task.isCancelled else { return }
            dnsEntryGapCheck = nil
            dnsEntryGapTold = true
            recordLifecycle(
                RuntimeEvent(kind: .health, event: "dns.entry_missing", detail: "after_seconds=\(dnsEntryGapNotice.components.seconds)"),
                level: .warning
            )
        }
    }

    /// A Stop or a Quit says nothing, however long it waits for work in flight before it reaches DNS.
    func endDNSEntryGapCheck() {
        dnsEntryGapCheck?.cancel()
        dnsEntryGapCheck = nil
    }

    /// The DNS error a running forwarder shows while macOS does not ask Conduit first, or nil. A full-tunnel VPN whose own DNS stays first
    /// is no error.
    var systemDNSError: String? {
        guard dnsServing == .entry else { return nil }
        let reason: String? = switch dnsEntry.state {
        case .idle, .relayOnly, .published(first: true): nil
        case .withheld(.vpnChanged), .withheld(.vpnUnreadable): nil
        case .published(first: false): "System DNS not applied: macOS asks another DNS server before Conduit."
        case .withheld(.targetRefused), .withheld(.targetSilent), .withheld(.targetUnverified):
            "System DNS not applied: Conduit's DNS does not answer the helper."
        case .withheld(.networkUnreadable): "System DNS not applied: the helper cannot read the Mac's network state."
        case .withheld(.publishCollision): "System DNS not applied: another program holds Conduit's DNS entry."
        case .withheld: "System DNS not applied"
        case .helperMissing: "System DNS not applied: Manage system DNS needs the helper. Install it in Settings."
        case .helperOutdated: "System DNS not applied: Manage system DNS needs a newer helper. Update it in Settings."
        case .helperRefused: "System DNS not applied: the helper refuses this build. Reinstall it in Settings."
        case .failed: "System DNS not applied"
        }
        guard let reason, networkAnswersForTheMac else { return reason }
        return reason + (reason.hasSuffix(".") ? " " : ". ") + Self.networkAnswersNotice
    }
}
