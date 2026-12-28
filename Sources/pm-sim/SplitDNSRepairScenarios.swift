// SPDX-License-Identifier: Apache-2.0
import Foundation
import PlatformMac
import ProxyKernel

/// #165 over `FakeMachine`: the policy both hosts share, `SplitDNSVPNGate`
/// and `SplitDNSEntryFileRepair` over a `DNSManager` with a journal, driven
/// the way the hosts drive it. The hosts themselves are app and daemon
/// executables pm-sim cannot link; their wiring is pinned by
/// `AppStateHarnessTests` and `DaemonRuntimeHostTests`.
///
/// A helper refusing callers fails the entry-file removal on a VPN drop;
/// nothing is retried while it still refuses; the first observation of it
/// available removes the file. A write refused with the tunnel up is not
/// replayed after the tunnel went down. A failure the helper is not behind
/// stays pending and backs off.
enum SplitDNSRepairScenarios {
    static func run() throws -> ScenarioResult {
        let began = Date()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pm-split-dns-repair-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { fputs("split-dns-repair cleanup failed: \(error.localizedDescription)\n", stderr) }
        }
        let machine = FakeMachine(resolverDirectory: directory.appendingPathComponent("resolver"))
        let journal = PlatformStateJournal(fileURL: directory.appendingPathComponent("platform-state.json"))
        let cleanupLog = RuntimeEventLog()
        let dns = DNSManager(privilegeClient: machine, resolverDirectory: machine.resolverDirectory.path, journal: journal,
                             eventSink: { cleanupLog.append($0) })
        var config = GenericDefaults.shared.makeConfig()
        config.dnsEntries = [DomainDNSEntry(domain: "corp.example", servers: ["10.0.0.53"])]
        var events: [RuntimeEvent] = []
        let report: (RuntimeEvent, LogLevel) -> Void = { event, _ in events.append(event) }
        func count(_ name: String) -> Int { events.filter { $0.event == name }.count }
        let logger = DiscardingLogSink()
        var gate = SplitDNSVPNGate()
        var repair = SplitDNSEntryFileRepair()

        // Phase 1: applied with the tunnel up; the helper then refuses every
        // caller, and the removal on a VPN drop fails.
        _ = gate.update(.connected)
        if let outcome = gate.reconcileEntryFiles(config: config, dnsManager: dns, logger: logger, runtimeStarted: true) {
            repair.record(outcome, source: .vpnTransition, report: report)
        }
        machine.privilege.failingDomains = ["corp.example"]
        if gate.update(.disconnected(reason: .networkLost)),
           let outcome = gate.reconcileEntryFiles(config: config, dnsManager: dns, logger: logger, runtimeStarted: true) {
            repair.record(outcome, source: .vpnTransition, report: report)
        }
        let strandedAndReported = machine.resolverFile(for: "corp.example") != nil
            && repair.pending?.operation == .remove && count("platform.split_dns_failed") == 1

        // A later VPN sweep has no configured entries. Its recorded residue is temporarily inaccessible (#445).
        var edited = config
        edited.dnsEntries = []
        let root = machine.resolverDirectory.path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root)
        let observation = SplitDNSEntryFileRepair.Observation.after(.succeeded(.remove), config: edited, dnsManager: dns)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root)
        repair.record(observation.outcome, source: .vpnTransition, residue: observation.residue, report: report)
        let inspectionPending = repair.pending?.operation == .remove && count("platform.split_dns_repaired") == 0
            && cleanupLog.events.contains { $0.event == "platform.resolver_inspection_failed" }
            && machine.resolverFile(for: "corp.example") != nil

        // Phase 2: the helper is still refusing; an observation retries nothing.
        let quietWhileRefused = !repair.shouldRetry(helperAvailable: false)

        // Phase 3: the helper takes callers again; the first observation of
        // it available removes the file, with no VPN report.
        machine.privilege.failingDomains = []
        if repair.shouldRetry(helperAvailable: true) {
            repair.retry(trigger: "helper_available", gate: gate, config: config, resolversManaged: true,
                         dnsManager: dns, logger: logger, runtimeStarted: true, report: report)
        }
        let repaired = machine.resolverFile(for: "corp.example") == nil && repair.pending == nil
            && count("platform.split_dns_repaired") == 1 && !journal.hasRecords(for: .resolverFile)

        // Phase 4: a write refused with the tunnel up; the tunnel goes down
        // before the helper is back (the flip removes nothing: no file). The
        // retry removes, never writes.
        _ = gate.update(.connected)
        machine.privilege.failingDomains = ["corp.example"]
        if let outcome = gate.reconcileEntryFiles(config: config, dnsManager: dns, logger: logger, runtimeStarted: true) {
            repair.record(outcome, source: .vpnTransition, report: report)
        }
        _ = gate.update(.disconnected(reason: .userInitiated))
        machine.privilege.failingDomains = []
        let appliesBefore = machine.privilege.commands(matching: .applyDNS).count
        repair.retry(trigger: "helper_available", gate: gate, config: config, resolversManaged: true,
                     dnsManager: dns, logger: logger, runtimeStarted: true, report: report)
        let noStaleWrite = machine.privilege.commands(matching: .applyDNS).count == appliesBefore
            && machine.resolverFile(for: "corp.example") == nil && repair.pending == nil

        // Phase 5: a failure the helper is not behind stays pending, and the
        // helper check backs off up to its limit.
        let foreign = "nameserver 192.0.2.2\nsearch home.example\n"
        try foreign.write(to: machine.resolverDirectory.appendingPathComponent("corp.example"), atomically: true, encoding: .utf8)
        _ = gate.update(.connected)
        machine.privilege.failingDomains = ["corp.example"]
        if let outcome = gate.reconcileEntryFiles(config: config, dnsManager: dns, logger: logger, runtimeStarted: true) {
            repair.record(outcome, source: .vpnTransition, report: report)
        }
        let base = Duration.seconds(60)
        let firstDelay = repair.helperCheckDelay(base: base)
        for _ in 0..<8 {
            repair.retry(trigger: "helper_check", gate: gate, config: config, resolversManaged: true,
                         dnsManager: dns, logger: logger, runtimeStarted: true, report: report)
        }
        let backedOff = repair.pending?.attempts == 9 && firstDelay == base
            && repair.helperCheckDelay(base: base) == base * SplitDNSEntryFileRepair.helperCheckBackoffLimit

        // A refusal before a first write must not give switch-off cleanup
        // ownership of another program's file (#443).
        machine.privilege.failingDomains = []
        let before = machine.privilege.commands(matching: .removeDNS).count
        try dns.clearRecorded(configs: [config], logger: logger)
        let untouched = machine.resolverFile(for: "corp.example") == foreign
            && machine.privilege.commands(matching: .removeDNS).count == before

        let outcomes = cleanupLog.events.filter { $0.event == "platform.resolver_cleanup" }.compactMap(\.detail)
        let accounted = outcomes.contains("source=vpn_disconnected removed=0 skipped=0 failed=1")
            && outcomes.contains("source=vpn_disconnected removed=1 skipped=0 failed=0")
            && !outcomes.contains { $0.hasPrefix("source=switch_off ") }

        return ScenarioResult(
            name: "split-dns-helper-retry", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("the removal failure and its successful retry have separate cleanup events", accounted),
                .init("a refused first write leaves a foreign resolver alone at switch-off", untouched),
                .init("a refused removal on a VPN drop leaves the entry file and reports it", strandedAndReported),
                .init("a denied residue inspection reports the failure and keeps the repair pending (#445)", inspectionPending),
                .init("nothing is retried while the helper still refuses", quietWhileRefused),
                .init("the first observation of the helper available removes the file, with its events", repaired),
                .init("a write refused with the tunnel up is not replayed after it went down", noStaleWrite),
                .init("a failure the helper is not behind stays pending and backs off to the limit", backedOff),
            ],
            notes: ["events=\(events.map(\.event).joined(separator: ","))"]
        )
    }
}
