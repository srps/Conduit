// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Foundation
import HelperSupport
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import PlatformMac
import ProxyKernel

enum DNSEntryScenarios {
    static let corpIP = "198.51.100.10"
    private static let publicIP = "203.0.113.7"
    private static let vpnAnswerIP = "198.51.100.20"
    private static let internalName = "host.corp.example"
    private static let publicName = "www.example.com"
    private static let service = "com.cisco.anyconnect"
    private static let tunnelServers = ["192.0.2.53"]
    private static let entryEvents: Set<String> = [
        "dns.entry_published", "dns.entry_withheld", "dns.entry_withdrawn", "dns.entry_failed", "dns.entry_not_first",
        "dns.entry_order_unreadable",
    ]

    /// 0082 without a VPN: one DNS Start publishes the entry, a Stop ends it, and no DNS server is written anywhere.
    @RuntimeActor
    static func withoutVPN() async throws -> ScenarioResult {
        try await run(name: "dns-entry-without-vpn") { stage, check in
            check("the DNS Start returns with the entry published", stage.ownKey == DNSEntryPublisher.ownKey)
            check("the relay serves the forwarder", stage.machine.dnsRelay.target == stage.host.status().bindings.dnsPort)
            check("with no VPN the relay knows no other server", stage.machine.fakeRelay?.servers == [])
            check("no error is shown", stage.host.snapshot()?.dnsError == nil)
            check("Conduit answers", try await stage.resolve(publicName) == publicIP)
            stage.machine.resolverOrderIgnoresOwnKey = true
            stage.vpn.emit(.unknown)
            check("an order that puts another resolver first is reported and shown", try await stage.until {
                stage.events.contains { $0.event == "dns.entry_not_first" } && stage.host.snapshot()?.dnsError != nil
            })
            stage.machine.resolverOrderIgnoresOwnKey = false
            stage.vpn.emit(.disconnected(reason: .userInitiated))
            check("and no longer once the entry is first", try await stage.until { stage.host.snapshot()?.dnsError == nil })
            await stage.host.stopRuntime()
            check("a Stop ends the entry and the relay", stage.ownKey == nil && !stage.machine.dnsRelayRunning)
            check("no DNS server was written into the network settings",
                  stage.machine.privilege.commands.allSatisfy { $0.0 == .stopDNSRelay })
        } verify: { events, check in
            check("the entry is published once and withdrawn once, by the Stop",
                  names(events).filter { $0.hasPrefix("dns.entry_published") || $0.hasPrefix("dns.entry_withdrawn") }
                      == ["dns.entry_published service=none", "dns.entry_withdrawn reason=stop"])
        }
    }

    /// An older helper knows nothing of the entry: the Mac's DNS is left alone, the reason is shown, and the update is picked up.
    @RuntimeActor
    static func olderHelper() async throws -> ScenarioResult {
        try await run(name: "dns-entry-older-helper", prepare: { $0.privilege.dnsEntryReply = .helperOutdated }, relayRuns: false) { stage, check in
            check("no entry and no relay", stage.ownKey == nil && !stage.machine.dnsRelayRunning)
            check("nothing is written into the network settings", stage.machine.privilege.commands.isEmpty)
            check("DNS shows that the helper needs the update",
                  stage.host.snapshot()?.dnsError?.contains("needs a newer helper") == true)
            check("the forwarder still answers whoever asks it", try await stage.resolve(publicName) == publicIP)
            stage.machine.privilege.dnsEntryReply = .published
            stage.vpn.emit(.unknown)
            check("after the update the entry is published", try await stage.until {
                stage.ownKey != nil && stage.host.snapshot()?.dnsError == nil
            })
        } verify: { events, check in
            check("one event names the older helper", names(events).filter { $0.hasPrefix("dns.entry_withheld") }
                == ["dns.entry_withheld reason=helper_outdated"])
        }
    }

    /// No helper at all, and one whose path another program holds: neither takes the Mac's DNS, and each says what to do.
    @RuntimeActor
    static func noEntryPossible() async throws -> ScenarioResult {
        try await run(name: "dns-entry-not-possible", prepare: { $0.privilege.dnsEntryReply = .helperMissing }, relayRuns: false) { stage, check in
            check("without a helper there is no entry and no relay", stage.ownKey == nil && !stage.machine.dnsRelayRunning)
            check("DNS shows that it needs the helper", stage.host.snapshot()?.dnsError?.contains("needs the helper") == true)
            check("the forwarder still answers whoever asks it", try await stage.resolve(publicName) == publicIP)

            let foreign: [String: DNSEntryValue] = ["ServerAddresses": .strings(["127.0.0.2"])]
            stage.machine.dnsEntryStore.placeForeignKey(foreign)
            stage.machine.privilege.dnsEntryReply = .published
            stage.vpn.emit(.unknown)
            check("another program's key is reported", try await stage.until {
                stage.host.snapshot()?.dnsError?.contains("another program holds") == true
            })
            check("and left alone", stage.ownKey == foreign)
            await stage.host.stopRuntime()
            check("by a Stop too", stage.ownKey == foreign)
            stage.machine.dnsEntryStore.configdRestart()
        } verify: { events, check in
            check("each cause is told once", names(events).filter { $0.hasPrefix("dns.entry_withheld") }
                == ["dns.entry_withheld reason=helper_missing", "dns.entry_withheld reason=publish_collision service=none"])
        }
    }

    @RuntimeActor
    static func publishes() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-publishes") { stage, check in
            try await stage.connect()
            check("the helper publishes its own key once the set is live", try await stage.until { stage.ownKey != nil })
            check("the key is a domainless supplemental resolver", stage.ownKey == DNSEntryPublisher.ownKey)
            check("the VPN's key keeps its servers", stage.machine.dnsEntryStore.serverAddresses(service) == tunnelServers)
            stage.publish()
            try await stage.pass()
            check("with the own key in the store, the tunnel's server still answers internal names",
                  try await stage.resolve(internalName) == corpIP)
            check("the tunnel is named once, with the servers the client published", stage.tunnelAsks == [nil, tunnelServers])
        } verify: { events, check in
            let lines = names(events)
            let set = lines.firstIndex { $0.hasPrefix("dns.split_table_changed detected_domains=1") }
            let published = lines.firstIndex { $0 == "dns.entry_published service=\(service)" }
            check("the set is in use before the entry comes before the VPN's servers", set != nil && published != nil && set! < published!)
            check("the parser ignored the own key: the set never changed",
                  events.filter { $0.event == "dns.split_detected" }.compactMap(\.detail)
                      == ["interface=utun6 domains=corp.example servers=1 outcome=applied",
                          "interface=utun6 domains=corp.example servers=1 outcome=cleared"])
            check("resolver #1 is the helper's", !lines.contains { $0.hasPrefix("dns.entry_not_first") || $0.hasPrefix("dns.entry_order_unreadable") })
            check("nothing failed", !lines.contains { $0.hasPrefix("dns.entry_failed") })
        }
    }

    @RuntimeActor
    static func disconnect() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-disconnect") { stage, check in
            try await stage.connect()
            check("the app has seen the key under the VPN", try await stage.landed())

            stage.machine.dnsEntryStore.clientRemove(service)
            check("the key stays when the VPN goes", stage.ownKey != nil)
            check("and the relay forgets the VPN's servers", stage.machine.fakeRelay?.servers == [])
            stage.publish()
            check("the reading without the tunnel stops naming it", try await stage.until { stage.tunnelAsks == [nil, tunnelServers, nil] })
            try await stage.report(.disconnected(reason: .userInitiated), live: [])
            try await stage.pass()
            check("the key is still there", stage.ownKey != nil)

            try await stage.connect()
            check("a reconnect publishes under the VPN again", try await stage.landed(2))
            stage.publish()
            try await stage.report(.disconnected(reason: .networkLost), live: [])
            check("the gate turning off gives the VPN's own DNS its place back", try await stage.until { stage.ownKey == nil })
            try await stage.pass()
        } verify: { events, check in
            let lines = names(events)
            check("resolver #1 was the helper's while the app read it", !lines.contains { $0.hasPrefix("dns.entry_not_first") || $0.hasPrefix("dns.entry_order_unreadable") })
            let gate = lines.lastIndex { $0.hasPrefix("dns.entry_withdrawn reason=vpn_changed") }
            let dropped = lines.lastIndex { $0.hasPrefix("dns.split_table_changed detected_domains=0") && $0.hasSuffix("reason=vpn_disconnected") }
            check("the key goes before the set drops", gate != nil && dropped != nil && gate! < dropped!)
        }
    }

    @RuntimeActor
    static func stop() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-stop") { stage, check in
            try await stage.connect()
            check("the key lands", try await stage.landed())

            try await stage.setManageSystemDNS(false)
            check("turning Manage system DNS off withdraws the key and stops the relay",
                  try await stage.until { stage.ownKey == nil && !stage.machine.dnsRelayRunning })
            stage.publish()
            try await stage.pass()
            check("and nothing asks for it again", stage.ownKey == nil)

            try await stage.setManageSystemDNS(true)
            check("turning it back on publishes again", try await stage.until { stage.ownKey != nil && stage.machine.dnsRelayRunning })
            stage.publish()
            await stage.host.stopRuntime()
            check("a Stop withdraws the key and stops the relay", stage.ownKey == nil && !stage.machine.dnsRelayRunning)
        } verify: { events, check in
            check("each withdrawal is the stop's", names(events).filter { $0.hasPrefix("dns.entry_withdrawn reason=stop") }.count == 2)
            check("nothing failed", !names(events).contains { $0.hasPrefix("dns.entry_failed") })
        }
    }

    @RuntimeActor
    static func tcpBindFails() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-tcp-bind-fails", prepare: { $0.dnsTCPRelayBindFails = true }) { stage, check in
            check("the UDP half serves without the TCP one", stage.machine.dnsRelayRunning && !stage.machine.dnsTCPRelayRunning)
            try await stage.connect()
            try await stage.pass()
            check("the helper holds the key back while its relay has no TCP half", stage.ownKey == nil)
            check("internal names still reach the tunnel's servers", try await stage.resolve(internalName) == corpIP)
            stage.machine.dnsTCPRelayBindFails = false
            // One tick brings the relay's TCP half back, the next one's probe is answered.
            stage.machine.tickHelper()
            stage.machine.tickHelper()
            check("the helper's own retry brings the relay and the key, with no new ask", stage.ownKey != nil)
        } verify: { events, check in
            check("the failure is reported once", names(events).filter { $0.hasPrefix("dns.entry_failed operation=serve") }.count == 1)
        }
    }

    @RuntimeActor
    static func splitTunnel() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-split-tunnel") { stage, check in
            stage.machine.dnsEntryStore.setTunnel("split", .init(dns: [
                "ServerAddresses": .strings(tunnelServers),
                "SupplementalMatchDomains": .strings(["corp.example"]),
            ], overridePrimary: false))
            stage.publish()
            try await stage.report(.connected, live: ["utun3"])
            check("the split tunnel's server answers its domain", try await stage.resolve(internalName) == corpIP)
            try await stage.pass()
            check("no tunnel is named to the helper", stage.tunnelAsks == [nil])
            check("the key stays, as without a VPN", stage.ownKey != nil)
            check("and the relay knows no other server", stage.machine.fakeRelay?.servers == [])
        } verify: { events, check in
            check("the entry never went before the Stop", names(events.filter { entryEvents.contains($0.event) })
                == ["dns.entry_published service=none", "dns.entry_withdrawn reason=stop"])
        }
    }

    /// A full tunnel whose client lists no server Conduit could ask keeps its own DNS, until it lists one.
    @RuntimeActor
    static func noUsableServer() async throws -> ScenarioResult {
        try await run(name: "dns-entry-vpn-without-usable-server") { stage, check in
            check("without a VPN the entry is up", stage.ownKey != nil)
            try await stage.connect(servers: ["127.0.0.1"])
            check("the VPN's own DNS comes first", try await stage.until { stage.ownKey == nil })
            stage.publish()
            try await stage.pass()
            check("no tunnel is named to the helper", stage.tunnelAsks == [nil])
            check("the relay knows no other server", stage.machine.fakeRelay?.servers == [])

            try await stage.republishDNS()
            check("a server it can ask brings the entry back", try await stage.landed())
            check("internal names reach it", try await stage.resolve(internalName) == corpIP)
        } verify: { events, check in
            let lines = names(events.filter { entryEvents.contains($0.event) })
            check("the withdrawal and the return are told once each", lines == [
                "dns.entry_published service=none", "dns.entry_withdrawn reason=vpn_changed service=none",
                "dns.entry_published service=\(service)", "dns.entry_withdrawn reason=stop",
            ])
        }
    }

    @RuntimeActor
    static func flap() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-flap") { stage, check in
            try await stage.connect()
            check("the key lands", try await stage.landed())

            for round in 1...5 {
                try await stage.withdrawIPv4()
                check("flap \(round): the key stays while the VPN is not primary", stage.ownKey != nil)
                if round == 1 {
                    try await stage.report(.reasserting, live: ["utun6"])
                    try await stage.report(.connected, live: ["utun6"])
                }
                try await stage.republishDNS()
                try await stage.republish(primary: false)
                try await stage.republish(primary: true)
                check("flap \(round): the key is up once the VPN republishes", try await stage.until { stage.ownKey != nil })
            }
            check("the internal name still resolves through the tunnel's server", try await stage.resolve(internalName) == corpIP)
        } verify: { events, check in
            check("nothing failed", !names(events).contains { $0.hasPrefix("dns.entry_failed") })
        }
    }

    /// DNS section edits while the key is published: each restarts the forwarder on a port of its own, and the relay follows it (0073, #403).
    @RuntimeActor
    static func dnsEdit() async throws -> ScenarioResult {
        try await run(name: "dns-vpn-override-dns-edit") { stage, check in
            try await stage.connect()
            check("the key lands", try await stage.landed())

            for round in 1...5 {
                var edited = try ProxyConfigPersistence.load(in: stage.environment)
                edited.dohProviders.append("http://127.0.0.1:\(round)/dns-query")
                try ProxyConfigPersistence.save(edited, in: stage.environment)
                let reload = Task { @RuntimeActor in await stage.host.reloadConfiguration() }
                // Bounded: a round whose rebind this misses still checks the key.
                for _ in 0..<2_000 where stage.host.status().dnsRunState == "running" {
                    try await Task.sleep(for: .microseconds(100))
                }
                stage.vpn.emit(.connected)
                _ = await reload.value
                try await stage.pass()
                check("edit \(round): the key is published after the restart, and the relay serves the forwarder's port",
                      stage.ownKey != nil && stage.host.status().dnsRunState == "running"
                          && stage.machine.dnsRelay.target == stage.host.status().bindings.dnsPort)
            }
        } verify: { events, check in
            let lines = names(events)
            check("each edit restarted the forwarder",
                  lines.filter { $0.hasPrefix("config.dns_restart") }.count == 5)
            check("nothing failed", !lines.contains { $0.hasPrefix("dns.entry_failed") })
        }
    }

    @RuntimeActor
    static func ownKeyHelperDies() async throws -> ScenarioResult {
        try await run(name: "dns-own-key-helper-dies") { stage, check in
            try await stage.connect()
            check("the key lands", try await stage.landed())

            stage.machine.killHelper()
            check("configd removes the dead session's key", stage.ownKey == nil)
            stage.publish()
            check("the app sees it go and reports the helper it cannot reach",
                  try await stage.until { stage.events.contains { $0.event == "dns.entry_failed" } })
            let began = ContinuousClock.now
            stage.machine.startHelper()
            check("the app asks the fresh helper and the key returns", try await stage.until { stage.ownKey != nil })
            check("without waiting for the 30 s check", ContinuousClock.now - began < .seconds(8))
            check("lookups resolve", try await stage.resolve(internalName) == corpIP)
            check("no error is left", try await stage.until { stage.host.snapshot()?.dnsError == nil })
        } verify: { events, check in
            check("and published again", names(events).filter { $0 == "dns.entry_published service=\(service)" }.count == 2)
        }
    }

    @RuntimeActor
    static func ownKeyConfigdRestart() async throws -> ScenarioResult {
        try await run(name: "dns-own-key-configd-restart") { stage, check in
            try await stage.connect()
            check("the key lands", try await stage.until { stage.ownKey != nil })
            stage.publish()
            try await stage.pass()
            let asks = stage.machine.privilege.dnsEntryRequests.count
            let before = publishes(stage.machine)

            stage.machine.dnsEntryStore.configdRestart()
            check("the helper republishes the key a configd restart dropped", stage.ownKey != nil)
            check("on its own, with no new ask", stage.machine.privilege.dnsEntryRequests.count == asks)
            check("once", publishes(stage.machine) == before + 1)
        } verify: { events, check in
            check("nothing failed", !names(events).contains { $0.hasPrefix("dns.entry_failed") })
        }
    }

    @RuntimeActor
    static func ownKeyConduitGone() async throws -> ScenarioResult {
        try await rig(name: "dns-own-key-conduit-gone") { rig, check in
            check("Conduit answers through the relay", try await rig.lookup().answer == publicIP)
            await rig.conduit.stop()
            let gone = try await rig.lookup()
            check("the key stays published until owner exit", rig.machine.dnsEntryStore.ownKey != nil)
            check("after the forwarder stops, the relay returns the VPN's answer", gone.answer == vpnAnswerIP)
            check("at once, on the refusal", gone.seconds < 1.0)
            rig.machine.ownerExited()
            check("the owner's exit withdraws the key and stops the relay",
                  rig.machine.dnsEntryStore.ownKey == nil && rig.relay.listeningPort == nil)
        }
    }

    @RuntimeActor
    static func ownKeyConduitHung() async throws -> ScenarioResult {
        try await rig(name: "dns-own-key-conduit-hung") { rig, check in
            check("Conduit answers through the relay", try await rig.lookup().answer == publicIP)
            rig.conduit.silent = true
            let hung = try await rig.lookup()
            check("a hung Conduit's lookup is answered by the VPN", hung.answer == vpnAnswerIP)
            check("within the probe's budget", hung.seconds >= 1.0 && hung.seconds < 2.5)
            check("the relay switched to the VPN's servers", rig.relay.mode == .vpn)
            check("the next lookup goes to them at once", try await rig.lookup().seconds < 0.5)
            rig.machine.tickHelper()
            rig.machine.tickHelper()
            check("two silent ticks keep the key", rig.machine.dnsEntryStore.ownKey != nil)
            rig.machine.tickHelper()
            check("the third withdraws it", rig.machine.dnsEntryStore.ownKey == nil
                && rig.machine.dnsEntryOutcomes.contains(.withdrawn(service: service, reason: .targetSilent)))
            rig.conduit.silent = false
            rig.machine.tickHelper()
            check("an answered probe brings the key and Conduit back",
                  rig.machine.dnsEntryStore.ownKey != nil && rig.relay.mode == .conduit)
            check("Conduit answers again", try await rig.lookup().answer == publicIP)
        }
    }

    @RuntimeActor
    static func ownKeyConduitProbeOnly() async throws -> ScenarioResult {
        var timing = DNSFailoverTiming()
        timing.entryLifetime = .seconds(2)
        return try await rig(name: "dns-own-key-conduit-probe-only", timing: timing) { rig, check in
            check("Conduit answers through the relay", try await rig.lookup().answer == publicIP)
            rig.conduit.probeOnly = true
            let first = try await rig.lookup()
            check("the probe still answers, so the relay waits on Conduit for the lookup's lifetime",
                  first.seconds >= 1.9)
            check("then the VPN answers it, on the asker's own socket", first.answer == vpnAnswerIP)
            check("the lookup Conduit lost is counted", rig.relay.conduitProgress(.udp).unanswered == 1)
            for tick in 1...2 {
                rig.machine.tickHelper()
                check("tick \(tick): the answered probe does not send the lookups back to Conduit", rig.relay.mode == .vpn)
                check("tick \(tick): they keep reaching the VPN's servers at once", try await rig.lookup().seconds < 0.5)
            }
            check("two ticks keep the key", rig.machine.dnsEntryStore.ownKey != nil)
            rig.machine.tickHelper()
            check("the third withdraws it", rig.machine.dnsEntryStore.ownKey == nil
                && rig.machine.dnsEntryOutcomes.contains(.withdrawn(service: service, reason: .targetSilent)))
            rig.machine.tickHelper()
            check("a probe answer alone does not bring it back", rig.machine.dnsEntryStore.ownKey == nil
                && rig.machine.dnsEntryOutcomes.contains { outcome in
                    if case .queriesUnanswered(_, .udp, 0, .silent) = outcome { true } else { false }
                })
            rig.conduit.probeOnly = false
            rig.machine.tickHelper()
            check("Conduit answering the dropped question brings the key and Conduit back",
                  rig.machine.dnsEntryStore.ownKey != nil && rig.relay.mode == .conduit)
            check("Conduit answers again", try await rig.lookup().answer == publicIP)
        }
    }

    @RuntimeActor
    static func ownKeyCleanupPending() async throws -> ScenarioResult {
        try await rig(name: "dns-own-key-cleanup-pending") { rig, check in
            check("Conduit answers through the relay", try await rig.lookup().answer == publicIP)
            let store = rig.machine.dnsEntryStore
            store.failsRead = true
            store.failsRemove = true
            store.closeLeavesKey = true
            do {
                try rig.machine.execute(.stopDNSRelay, values: [])
                check("a Stop that left the entry behind is no success", false)
            } catch {
                check("a Stop that left the entry behind is no success", "\(error)".contains("refused to remove"))
            }
            await rig.conduit.stop()
            check("a removal nobody can confirm leaves the key pending", store.ownKey != nil
                && rig.machine.dnsEntryOutcomes.contains { if case .cleanupPending = $0 { true } else { false } })
            check("the relay the key names stays up, on the VPN's servers",
                  rig.relay.listeningPort != nil && rig.relay.mode == .vpn)
            check("so lookups are still answered", try await rig.lookup().answer == vpnAnswerIP)
            rig.machine.tickHelper()
            check("a tick that still cannot remove it keeps both", store.ownKey != nil && rig.relay.listeningPort != nil)
            store.failsVPNRead = true
            rig.machine.tickHelper()
            check("a tick that cannot read the VPN's key keeps its servers",
                  rig.relay.route.servers == tunnelServers && store.ownKey != nil)
            check("so the lingering key is still answered", try await rig.lookup().answer == vpnAnswerIP)
            store.failsVPNRead = false
            store.failsRead = false
            store.failsRemove = false
            rig.machine.tickHelper()
            check("the next tick removes the key, and only then stops the relay", store.ownKey == nil
                && Array(rig.machine.dnsEntryOutcomes.suffix(2)) == [
                    .withdrawn(service: service, reason: .relayStopped), .relayStoppedAfterCleanup(service: service),
                ])
            check("the relay is stopped", rig.relay.listeningPort == nil)
        }
    }

    /// An older helper's record on a scratch path: the helper's start reports it and names the reconnect, and nothing
    /// writes the VPN's key or the record.
    @RuntimeActor
    static func legacyRecordAwaitsRecovery() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pm-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: scratch) } catch { fputs("scratch kept at \(scratch.path)\n", stderr) }
        }
        let file = VPNDNSOverrideLegacyFile(path: scratch.appendingPathComponent("record.json").path)
        try JSONEncoder().encode(VPNDNSOverrideLegacyRecord(serviceID: service, originals: tunnelServers))
            .write(to: URL(fileURLWithPath: file.path))
        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let store = machine.dnsEntryStore
        store.connectFullTunnel(service, servers: ["127.0.0.1"])

        let started = VPNDNSOverrideLegacyCheck.check(file: file) { _ in }
        check("the start reports the record and names the reconnect", started == .awaitingRecovery(service: service)
            && started.logLine.contains("Reconnect the VPN"))
        machine.tickHelper()
        store.configdRestart()
        check("no start, tick or store change touches the VPN's key", store.serverAddresses(service) == ["127.0.0.1"])
        check("the record stays where it is", FileManager.default.fileExists(atPath: file.path))
        return result(name: "dns-legacy-record-awaits-recovery", began: began, assertions: assertions, notes: [])
    }

    /// The relay alone, with two VPN servers: the first's socket cannot be made until it can.
    @RuntimeActor
    static func failoverServerSocketRecovers() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        let group = MultiThreadedEventLoopGroup.singleton
        let first = StandInDNSServer(ip: vpnAnswerIP)
        let second = StandInDNSServer(ip: corpIP)
        try await first.start(group: group)
        ScenarioCleanup.register { await first.stop() }
        try await second.start(group: group)
        ScenarioCleanup.register { await second.stop() }
        let broken = NIOLockedValueBox(true)
        let changes = NIOLockedValueBox<[DNSFailoverServerSocket]>([])
        let ports = ["192.0.2.53": first.port, "192.0.2.54": second.port]
        var timing = DNSFailoverTiming()
        timing.socketRetry = .milliseconds(200)
        let relay = DNSFailoverRelay(
            listenPort: 0, maximumTCPSessions: 8, timing: timing,
            serverEndpoint: { server in
                let down = server == "192.0.2.53" && broken.withLockedValue { $0 }
                return DNSFailoverEndpoint(host: "127.0.0.1", port: down ? 0 : ports[server] ?? 9)
            },
            serverSocket: { change in changes.withLockedValue { $0.append(change) } }
        )
        defer { relay.stop() }
        let conduit = StandInDNSServer(ip: publicIP)
        try await conduit.start(group: group)
        let conduitPort = conduit.port
        await conduit.stop()
        check("the relay starts", relay.start(targetPort: conduitPort).isEmpty)
        relay.setFailoverServers(["192.0.2.53", "192.0.2.54"])
        relay.setMode(.vpn)
        try await Task.sleep(for: .milliseconds(100))

        let skipped = try await Rig.lookup(relay)
        check("the second server answers while the first has no socket", skipped.answer == corpIP)
        check("at once, not after the server spacing", skipped.seconds < 0.9)
        check("the missing socket is reported with its retry", changes.withLockedValue { $0 }.contains {
            if case .unavailable(server: "192.0.2.53", _, _) = $0 { true } else { false }
        })
        broken.withLockedValue { $0 = false }
        try await Task.sleep(for: .seconds(1))
        check("the socket is made again on the backoff", changes.withLockedValue { $0 }.contains(.restored(server: "192.0.2.53")))
        check("and the first server is asked first again", try await Rig.lookup(relay).answer == vpnAnswerIP)
        return result(name: "dns-failover-server-socket-recovers", began: began, assertions: assertions,
                      notes: ["first asked: \(first.total); second asked: \(second.total)"])
    }

    @RuntimeActor
    final class Stage {
        let host: RuntimeHost
        let control: any RuntimeClient
        let machine: FakeMachine
        let vpn: FakeVPNStatusObserver
        let pushed: FakePushedResolverObserver
        let corp: CountingDNSServer
        let environment: RuntimeEnvironment

        init(
            host: RuntimeHost, control: any RuntimeClient, machine: FakeMachine, vpn: FakeVPNStatusObserver,
            pushed: FakePushedResolverObserver, corp: CountingDNSServer, environment: RuntimeEnvironment
        ) {
            self.host = host
            self.control = control
            self.machine = machine
            self.vpn = vpn
            self.pushed = pushed
            self.corp = corp
            self.environment = environment
        }

        var ownKey: [String: DNSEntryValue]? { machine.dnsEntryStore.ownKey }

        /// The tunnel's servers in each ask that differed from the one before it.
        var tunnelAsks: [[String]?] {
            machine.privilege.dnsEntryRequests.map { $0.tunnel?.servers }.reduce(into: []) { asks, next in
                if asks.isEmpty || asks[asks.count - 1] != next { asks.append(next) }
            }
        }

        var events: [RuntimeEvent] {
            (try? String(contentsOf: environment.eventsFile, encoding: .utf8))?.split(separator: "\n").compactMap {
                try? CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0.utf8))
            } ?? []
        }

        func connect(servers: [String] = tunnelServers) async throws {
            machine.dnsEntryStore.connectFullTunnel(service, servers: servers, extra: ["DomainName": .string("corp.example")])
            publish()
            try await report(.connected, live: ["utun6"])
        }

        var ipv6Published: Set<String> = []

        func withdrawIPv4() async throws {
            guard var tunnel = machine.dnsEntryStore.tunnel(service) else { return }
            tunnel.ipv4 = false
            machine.dnsEntryStore.setTunnel(service, tunnel)
            machine.dnsEntryStore.primaryService = nil
            ipv6Published.insert(service)
            publish()
            try await pass()
        }

        func republishDNS() async throws {
            ipv6Published.remove(service)
            machine.dnsEntryStore.clientRewrite(service, servers: tunnelServers)
            publish()
            try await pass()
        }

        func republish(primary: Bool) async throws {
            guard var tunnel = machine.dnsEntryStore.tunnel(service) else { return }
            tunnel.ipv4 = true
            tunnel.overridePrimary = true
            machine.dnsEntryStore.setTunnel(service, tunnel)
            machine.dnsEntryStore.primaryService = primary ? service : nil
            ipv6Published.insert(service)
            publish()
            try await pass()
        }

        /// The store as the monitor reads it, the helper's own key included.
        func publish() {
            var keys: [String: Any] = [:]
            for (id, interface) in [(service, "utun6"), ("split", "utun3")] {
                guard let tunnel = machine.dnsEntryStore.tunnel(id) else { continue }
                if let dns = tunnel.dns { keys["State:/Network/Service/\(id)/DNS"] = dns.mapValues(Self.plist) }
                if ipv6Published.contains(id) { keys["State:/Network/Service/\(id)/IPv6"] = ["InterfaceName": interface] }
                if tunnel.ipv4 {
                    var ipv4: [String: Any] = ["InterfaceName": interface]
                    if tunnel.overridePrimary { ipv4["OverridePrimary"] = 1 }
                    keys["State:/Network/Service/\(id)/IPv4"] = ipv4
                }
            }
            if let own = machine.dnsEntryStore.ownKey {
                keys["State:/Network/Service/\(HelperConstants.dnsEntryServiceID)/DNS"] = own.mapValues(Self.plist)
            }
            pushed.emit(PushedResolverReading.parse(store: keys))
            pushed.reportEntry(machine.dnsEntryStore.ownKey != nil)
        }

        private static func plist(_ value: DNSEntryValue) -> Any {
            switch value {
            case .string(let text): text
            case .number(let number): NSNumber(value: number)
            case .bool(let flag): NSNumber(value: flag)
            case .strings(let list): list
            case .numbers(let list): list.map { NSNumber(value: $0) }
            }
        }

        func pass() async throws {
            await host.settleObserverDeliveries()
        }

        /// The key is up and the app has confirmed its `count`th publish under the VPN.
        func landed(_ count: Int = 1) async throws -> Bool {
            let seen = try await until {
                ownKey != nil && events.filter { $0.event == "dns.entry_published" && $0.detail == "service=\(service)" }.count >= count
            }
            try await pass()
            return seen
        }

        func until(seconds: Int = 10, _ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<(seconds * 100) {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        func configure(_ change: (inout ProxyConfig) -> Void) async throws {
            var config = try ProxyConfigPersistence.load(in: environment, allowMissing: false)
            change(&config)
            try ProxyConfigPersistence.save(config, in: environment)
            _ = await host.reloadConfiguration()
        }

        func setManageSystemDNS(_ on: Bool) async throws {
            try PlatformConfigPersistence.save(PlatformIntegrationConfig(manageSystemDNS: on), in: environment)
            _ = await host.reloadConfiguration()
        }

        func report(_ state: VPNObservedState, live: [String]) async throws {
            vpn.liveInterfaceNames = live
            vpn.connectedInterfaceName = live.first
            vpn.emit(state)
            let expected: ControlVPNState = switch state {
            case .connected: .connected
            case .reasserting: .reasserting
            case .unknown: .unknown
            case .disconnected(reason: .userInitiated): .disconnected(.userInitiated)
            case .disconnected: .disconnected(.networkLost)
            }
            for _ in 0..<1000 {
                if try await control.readSnapshot(deadline: .after(.seconds(30), from: ContinuousClock.now)).vpnState == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ScenarioExecutionError(message: "the host never showed the VPN report \(expected)")
        }

        func resolve(_ name: String) async throws -> String? {
            guard let port = host.status().bindings.dnsPort else { return nil }
            let reply = try await DNSProbe.overUDP(query: DNSWireFormat.buildQuery(domain: name, txID: 0x5D49), port: port, timeout: 12)
            return reply.flatMap(DNSWireFormat.firstIPv4Answer)?.ip
        }
    }

    private static func publishes(_ machine: FakeMachine) -> Int {
        machine.dnsEntryOutcomes.filter { if case .published = $0 { true } else { false } }.count
    }

    private static func names(_ events: [RuntimeEvent]) -> [String] {
        events.map { "\($0.event) \($0.detail ?? "")" }
    }

    @RuntimeActor
    static func run(
        name: String,
        prepare: (FakeMachine) -> Void = { _ in },
        relayRuns: Bool = true,
        proxy: UpstreamProxy? = nil,
        dohPort: Int? = nil,
        serverAnswers: String = corpIP,
        systemNames: any SystemNameRules = NoSystemNameRules(),
        wake: FakeSystemWakeObserver = FakeSystemWakeObserver(),
        _ body: @RuntimeActor (Stage, (String, Bool) -> Void) async throws -> Void,
        verify: ([RuntimeEvent], (String, Bool) -> Void) -> Void
    ) async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

        let group = MultiThreadedEventLoopGroup.singleton
        let corp = CountingDNSServer(domain: "corp.example", ip: serverAnswers)
        try await corp.start(group: group)
        ScenarioCleanup.register { await corp.stop() }
        let doh = FakeAnsweringDoHProvider(group: group, ip: publicIP)
        try await doh.start()
        ScenarioCleanup.register { await doh.stop() }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(name)-\(UUID().uuidString)", isDirectory: true)
        let home = scratch.appendingPathComponent("home", isDirectory: true)
        let environment = RuntimeEnvironment.isolated(stateDirectory: scratch.appendingPathComponent("state", isDirectory: true))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let releaseFailures = NIOLockedValueBox(0)
        var session: StateRootSession?
        switch StateRootBootstrap.acquire(
            environment, createRootIfMissing: true, fileSystem: OSStateRootFileSystem(), leasing: OSStateWriterLeasing(),
            onReleaseFailure: { _ in releaseFailures.withLockedValue { $0 += 1 } }
        ) {
        case .success(let taken): session = taken
        case .failure(let failure): throw ScenarioExecutionError(message: "state root refused: \(failure)")
        }

        let upstream = try await ClosingUpstream.open()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [proxy ?? upstream.proxy]
        if proxy != nil { config.auth.mode = .none }
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = []
        config.dohProviders = ["http://127.0.0.1:\(dohPort ?? doh.port)/dns-query"]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(manageSystemDNS: true), in: environment)

        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        prepare(machine)
        let vpn = FakeVPNStatusObserver()
        let pushed = FakePushedResolverObserver()
        var tuning = DNSForwarderTuning()
        let corpPort = corp.port
        tuning.internalServerEndpoint = { _ in ("127.0.0.1", corpPort) }
        let host = try await RuntimeHost.open(
            stateSession: session!,
            logger: DiscardingLogSink(),
            startupAllowsMissing: false,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            terminalExit: {},
            effects: RuntimeHostEffects(
                privilege: { _ in RuntimePrivilegeAdapters(client: machine, helperStatus: nil) },
                credentials: InMemorySecretStore(),
                kerberosTicketRecovery: FakeKerberosTicketRecovery(),
                gss: .injected { NoGSS() },
                pacEvaluator: FakePacEvaluator(),
                connectivityProbe: .injected(proxy == nil ? SimulatedUpstreams.unreachable : SimulatedUpstreams.reachable),
                portHolderProbe: FakeListenerPortHolderProbe(),
                loopbackPortProbe: FakeLoopbackPortProbe().liveness(port:),
                commandRunner: { try machine.run($0, $1) },
                dnsProbe: { _ in machine.dnsRelayRunning ? .live : .notLive },
                relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(),
                networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in nil },
                vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: pushed,
                managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(), systemNames: systemNames,
                ciscoProfiles: FakeCiscoProfileDirectory(),
                wake: wake,
                homeDirectory: home,
                resolverDirectory: machine.resolverDirectory.path,
                stateFiles: StateFileAccess.operatingSystem()
            ),
            dnsForwarderTuning: tuning
        )

        do {
            try await host.startRuntime()
            let clients = try host.makeInMemoryControlClient(
                limits: try SplitDNSFollowsVPNScenarios.controlLimits(),
                clientFrameLimits: try ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
            )
            if relayRuns { check("the helper's relay runs once DNS is managed", machine.dnsRelayRunning) }
            let stage = Stage(
                host: host, control: clients.control, machine: machine, vpn: vpn, pushed: pushed, corp: corp,
                environment: environment
            )
            try await body(stage, check)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }

        await host.stopRuntime()
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        check("no own key is left after the Stop", machine.dnsEntryStore.ownKey == nil)
        do {
            let events = try String(contentsOf: environment.eventsFile, encoding: .utf8).split(separator: "\n").map {
                try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0.utf8))
            }
            verify(events, check)
            check("no entry event names a server address", !events.contains {
                entryEvents.contains($0.event) && ($0.detail ?? "").contains("192.0.2.")
            })
            if assertions.contains(where: { !$0.passed }) {
                notes.append("entry events: \(names(events.filter { entryEvents.contains($0.event) }))")
            }
        } catch {
            notes.append("events unreadable: \(error)")
            check("the events file is readable", false)
        }

        session = nil
        if settled == .settled, flush.allConfirmed, releaseFailures.withLockedValue({ $0 }) == 0 {
            do { try FileManager.default.removeItem(at: scratch) } catch { notes.append("scratch kept at \(scratch.path): \(error.localizedDescription)") }
        } else {
            notes.append("shutdown not confirmed: scratch kept at \(scratch.path)")
        }
        notes.append("helper asks: \(machine.privilege.dnsEntryRequests.count); publisher outcomes: \(machine.dnsEntryOutcomes.count)")
        return result(name: name, began: began, assertions: assertions, notes: notes)
    }

    /// The helper's half alone: a real fail-safe relay between a stand-in forwarder and a stand-in VPN server.
    final class Rig: @unchecked Sendable {
        let machine: FakeMachine
        let relay: DNSFailoverRelay
        let conduit: StandInDNSServer
        let vpnServer: StandInDNSServer

        init(machine: FakeMachine, relay: DNSFailoverRelay, conduit: StandInDNSServer, vpnServer: StandInDNSServer) {
            self.machine = machine
            self.relay = relay
            self.conduit = conduit
            self.vpnServer = vpnServer
        }

        func lookup() async throws -> (answer: String?, seconds: Double) {
            try await Self.lookup(relay)
        }

        static func lookup(_ relay: DNSFailoverRelay) async throws -> (answer: String?, seconds: Double) {
            guard let port = relay.listeningPort else { return (nil, 0) }
            let began = ContinuousClock.now
            let reply = try await DNSProbe.overUDP(
                query: DNSWireFormat.buildQuery(domain: publicName, txID: UInt16.random(in: 1...UInt16.max)), port: port, timeout: 5
            )
            let elapsed = ContinuousClock.now - began
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            return (reply.flatMap(DNSWireFormat.firstIPv4Answer)?.ip, seconds)
        }
    }

    @RuntimeActor
    private static func rig(
        name: String,
        timing: DNSFailoverTiming = .standard,
        _ body: @RuntimeActor (Rig, (String, Bool) -> Void) async throws -> Void
    ) async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

        let group = MultiThreadedEventLoopGroup.singleton
        let conduit = StandInDNSServer(ip: publicIP)
        try await conduit.start(group: group)
        ScenarioCleanup.register { await conduit.stop() }
        let vpnServer = StandInDNSServer(ip: vpnAnswerIP)
        try await vpnServer.start(group: group)
        ScenarioCleanup.register { await vpnServer.stop() }
        let vpnPort = vpnServer.port
        // Every VPN server the relay may try is the loopback stand-in; nothing leaves the Mac.
        let relay = DNSFailoverRelay(listenPort: 0, maximumTCPSessions: 64, timing: timing, serverEndpoint: { _ in
            DNSFailoverEndpoint(host: "127.0.0.1", port: vpnPort)
        })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(name)-\(UUID().uuidString)", isDirectory: true)
        let machine = FakeMachine(resolverDirectory: scratch, dnsRelay: relay)
        defer {
            relay.stop()
            do { try FileManager.default.removeItem(at: scratch) } catch { fputs("scratch kept at \(scratch.path)\n", stderr) }
        }

        do {
            machine.dnsEntryStore.connectFullTunnel(service, servers: tunnelServers)
            let reply = try machine.serveDNS(port: conduit.port, tunnel: DNSEntryTunnel(service: service, servers: tunnelServers))
            check("both halves of the relay listen", relay.listeningPort != nil)
            check("the key is published", reply == .published && machine.dnsEntryStore.ownKey == DNSEntryPublisher.ownKey)
            try await body(Rig(machine: machine, relay: relay, conduit: conduit, vpnServer: vpnServer), check)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }
        notes.append("conduit asked: \(conduit.total); vpn asked: \(vpnServer.total)")
        return result(name: name, began: began, assertions: assertions, notes: notes)
    }

    private static func result(name: String, began: Date, assertions: [ScenarioAssertion], notes: [String]) -> ScenarioResult {
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }
}

/// A DNS server on UDP and TCP that answers every A query with one address, and the reserved probe name NXDOMAIN as
/// Conduit's forwarder does; it can be made silent, or to answer the probe name alone.
final class StandInDNSServer: @unchecked Sendable {
    private let ip: String
    private let state = NIOLockedValueBox((silent: false, probeOnly: false, asked: 0))
    private let channel = NIOLockedValueBox<Channel?>(nil)
    private let stream = NIOLockedValueBox<Int32>(-1)

    init(ip: String) {
        self.ip = ip
    }

    var port: Int { channel.withLockedValue { $0?.localAddress?.port } ?? 0 }
    var total: Int { state.withLockedValue { $0.asked } }

    var silent: Bool {
        get { state.withLockedValue { $0.silent } }
        set { state.withLockedValue { $0.silent = newValue } }
    }

    var probeOnly: Bool {
        get { state.withLockedValue { $0.probeOnly } }
        set { state.withLockedValue { $0.probeOnly = newValue } }
    }

    /// The kernel picks the UDP port, and another process may hold that number on TCP, so a refused pair is given up for a new one.
    func start(group: EventLoopGroup) async throws {
        var attemptsLeft = LocalDNSForwarder.ephemeralPairAttempts
        while true {
            let handler = Responder(ip: ip, state: state)
            let bound = try await DatagramBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(handler) }
                .bind(host: "127.0.0.1", port: 0)
                .get()
            do {
                try listenTCP(port: bound.localAddress?.port ?? 0)
                channel.withLockedValue { $0 = bound }
                return
            } catch {
                try await bound.close()
                attemptsLeft -= 1
                guard attemptsLeft > 0 else { throw error }
            }
        }
    }

    func stop() async {
        let fd = stream.withLockedValue { current in defer { current = -1 }; return current }
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        guard let bound = channel.withLockedValue({ current in defer { current = nil }; return current }) else { return }
        do { try await bound.close() } catch { fputs("stand-in DNS server close failed: \(error)\n", stderr) }
    }

    typealias State = NIOLockedValueBox<(silent: Bool, probeOnly: Bool, asked: Int)>

    fileprivate static func reply(to query: [UInt8], ip: String, state: State) -> [UInt8]? {
        let (silent, probeOnly) = state.withLockedValue { current in
            current.asked += 1
            return (current.silent, current.probeOnly)
        }
        guard !silent else { return nil }
        if DNSWireFormat.isForwarderProbe(query) { return DNSWireFormat.emptyDNSResponse(originalQuery: query, rcode: 3) }
        guard !probeOnly else { return nil }
        return DNSWireFormat.synthesizeDirectResponse(originalQuery: query, ip: ip)
    }

    private func listenTCP(port: Int) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard fd >= 0, bound == 0, listen(fd, 16) == 0 else {
            if fd >= 0 { close(fd) }
            throw POSIXError(.EADDRINUSE)
        }
        stream.withLockedValue { $0 = fd }
        let (ip, state) = (ip, state)
        Thread {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                Thread { Self.serve(client, ip: ip, state: state) }.start()
            }
        }.start()
    }

    private static func serve(_ client: Int32, ip: String, state: State) {
        defer { close(client) }
        func readFully(_ count: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                let got = bytes.withUnsafeMutableBytes { read(client, $0.baseAddress! + filled, count - filled) }
                guard got > 0 else { return nil }
                filled += got
            }
            return bytes
        }
        while let prefix = readFully(2), let query = readFully(Int(prefix[0]) << 8 | Int(prefix[1])) {
            guard let answer = reply(to: query, ip: ip, state: state) else { continue }
            let framed = [UInt8(answer.count >> 8), UInt8(answer.count & 0xFF)] + answer
            guard write(client, framed, framed.count) == framed.count else { return }
        }
    }

    private final class Responder: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        typealias OutboundOut = AddressedEnvelope<ByteBuffer>

        private let ip: String
        private let state: StandInDNSServer.State

        init(ip: String, state: StandInDNSServer.State) {
            self.ip = ip
            self.state = state
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let envelope = unwrapInboundIn(data)
            var buffer = envelope.data
            let query = buffer.readBytes(length: buffer.readableBytes) ?? []
            guard let answer = StandInDNSServer.reply(to: query, ip: ip, state: state) else { return }
            var out = context.channel.allocator.buffer(capacity: answer.count)
            out.writeBytes(answer)
            context.writeAndFlush(wrapOutboundOut(AddressedEnvelope(remoteAddress: envelope.remoteAddress, data: out)), promise: nil)
        }
    }
}
