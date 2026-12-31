// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Darwin
import Foundation
import HelperSupport
import NIOConcurrencyHelpers
import NIOPosix
import PlatformMac
import ProxyKernel

/// Decision 0082 on a Mac with no VPN: what a program's lookup gets while Conduit runs, hangs or dies. The helper's own policy and relay run
/// here between a stand-in forwarder and a stand-in for the network's DNS server; only the dynamic store is a fake.
enum DNSEntryWithoutVPNScenarios {
    private static let name = "public.example"
    private static let conduitIP = "198.51.100.1"
    private static let networkIP = "198.51.100.2"

    /// A process that stands for Conduit, so its death is the kernel's own report.
    private final class Owner {
        private let process = Process()
        private let queue = kqueue()
        var pid: pid_t { process.processIdentifier }

        init() throws {
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["120"]
            try process.run()
            var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
            guard kevent(queue, &change, 1, nil, 0, nil) == 0 else {
                throw ScenarioExecutionError(message: "pid \(pid) cannot be watched: \(String(cString: strerror(errno)))")
            }
        }

        /// Returns once the kernel has told the watch the helper keeps.
        func crash() throws {
            Darwin.kill(pid, SIGKILL)
            var event = kevent()
            var limit = timespec(tv_sec: 10, tv_nsec: 0)
            guard kevent(queue, nil, 0, &event, 1, &limit) == 1, pid_t(event.ident) == pid else {
                throw ScenarioExecutionError(message: "the kernel did not report the exit of pid \(pid) within 10 s")
            }
        }

        deinit {
            close(queue)
            if process.isRunning { Darwin.kill(pid, SIGKILL) }
        }
    }

    private struct Rig {
        let machine: FakeMachine
        let relay: DNSFailoverRelay
        let conduit: StandInDNSServer
        let network: StandInDNSServer

        var published: Bool { machine.dnsEntryStore.ownKey != nil }

        /// A program's lookup: macOS asks the entry's server while the entry exists, and the network's own otherwise.
        func lookup(over transport: DNSFailoverTransport = .udp, timeout: Int = 5) async throws -> String? {
            guard let port = published ? relay.listeningPort : network.port else { return nil }
            let query = DNSWireFormat.buildQuery(domain: name, txID: UInt16.random(in: 1...UInt16.max))
            let reply = switch transport {
            case .udp: try await DNSProbe.overUDP(query: query, port: port, timeout: timeout)
            case .tcp: try await DNSProbe.overTCP(query: query, port: port, timeout: timeout)
            }
            return reply.flatMap(DNSWireFormat.firstIPv4Answer)?.ip
        }

        func bothAnswer(_ ip: String) async throws -> Bool {
            let udp = try await lookup(over: .udp)
            let tcp = try await lookup(over: .tcp)
            return udp == ip && tcp == ip
        }

        func serve(as owner: Owner) throws -> DNSEntryReply {
            machine.callerPID = owner.pid
            return try machine.serveDNS(port: conduit.port, tunnel: nil)
        }
    }

    /// Conduit crashes, or only its forwarder is gone.
    static func conduitGone() async throws -> ScenarioResult {
        try await run("dns-entry-conduit-gone") { rig, check, notes in
            let first = try Owner(), second = try Owner()
            check("the entry is published", try rig.serve(as: first) == .published)
            check("lookups go through Conduit over UDP and TCP", try await rig.bothAnswer(conduitIP))
            check("a second Conduit takes the entry over", try rig.serve(as: second) == .published)
            try first.crash()
            rig.machine.ownerExited(first.pid)
            check("the first one's exit changes nothing for it", try await rig.bothAnswer(conduitIP))
            check("no lookup reached the network's server", rig.network.total == 0)

            let began = ContinuousClock.now
            try second.crash()
            rig.machine.ownerExited(second.pid)
            let answer = try await rig.lookup()
            let gap = ContinuousClock.now - began
            check("after a crash the network's own server answers", answer == networkIP)
            check("within a second of the kill", gap < .seconds(1))
            check("over TCP too", try await rig.lookup(over: .tcp) == networkIP)
            check("no relay is left", rig.relay.listeningPort == nil)
            notes.append("kill to first answer: \(gap)")

            let third = try Owner()
            check("the next Conduit has the entry at once", try rig.serve(as: third) == .published)
            check("and its answers", try await rig.bothAnswer(conduitIP))
            await rig.conduit.stop()
            let asked = rig.network.total
            check("a lookup while only the forwarder is gone fails", try await rig.lookup(timeout: 2) == nil)
            check("and reaches no other server through the relay", rig.network.total == asked)
            rig.machine.tickHelper()
            check("one refused tick keeps the entry", rig.published)
            rig.machine.tickHelper()
            check("two refused ticks take it", !rig.published)
            check("and the network's own server answers", try await rig.bothAnswer(networkIP))
        }
    }

    /// A slow Conduit and one that answers nothing look alike to a lookup that waits; only the second may lose the entry.
    static func conduitHung() async throws -> ScenarioResult {
        try await run("dns-entry-conduit-hung") { rig, check, _ in
            let owner = try Owner()
            check("the entry is published", try rig.serve(as: owner) == .published)
            rig.conduit.probeOnly = true
            check("a lookup behind a slow proxy waits", try await rig.lookup(timeout: 1) == nil)
            for _ in 1...6 { rig.machine.tickHelper() }
            check("and a minute of that keeps the entry", rig.published)
            check("and none reached another server", rig.network.total == 0)

            rig.conduit.probeOnly = false
            rig.conduit.silent = true
            rig.machine.tickHelper()
            rig.machine.tickHelper()
            check("two silent ticks keep the entry", rig.published)
            rig.machine.tickHelper()
            check("the third takes it, 30 s after Conduit stopped answering", !rig.published)
            check("and the network's own server answers", try await rig.bothAnswer(networkIP))

            rig.conduit.silent = false
            rig.machine.tickHelper()
            check("one answered probe brings the entry back", rig.published)
            check("and Conduit's answers", try await rig.bothAnswer(conduitIP))
        }
    }

    /// The store will not let go of the entry of a Conduit that is gone, so the relay behind it asks the network's own servers.
    static func removalRefused() async throws -> ScenarioResult {
        try await run("dns-entry-removal-refused") { rig, check, _ in
            let owner = try Owner(), store = rig.machine.dnsEntryStore
            store.networkServers = ["203.0.113.53"]
            check("the entry is published", try rig.serve(as: owner) == .published)
            check("and lookups go through Conduit", try await rig.bothAnswer(conduitIP))
            store.failsRemove = true
            store.closeLeavesKey = true
            await rig.conduit.stop()
            try owner.crash()
            rig.machine.ownerExited(owner.pid)
            check("the entry stays, with its relay", rig.published && rig.relay.listeningPort != nil)
            check("and the network's own server answers behind it", try await rig.bothAnswer(networkIP))
            store.failsRemove = false
            rig.machine.tickHelper()
            check("the next tick takes both", !rig.published && rig.relay.listeningPort == nil)
            check("and the network's own server answers", try await rig.bothAnswer(networkIP))
        }
    }

    private static func run(
        _ name: String, _ body: (Rig, (String, Bool) -> Void, inout [String]) async throws -> Void
    ) async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

        func server(_ ip: String) async throws -> StandInDNSServer {
            let server = StandInDNSServer(ip: ip)
            try await server.start(group: MultiThreadedEventLoopGroup.singleton)
            await ScenarioCleanup.register { await server.stop() }
            return server
        }
        let conduit = try await server(conduitIP), network = try await server(networkIP)
        // The relay must know no server here while the entry is wanted. One it asked anyway would be the network's, so the count shows it.
        let networkPort = network.port
        let relay = DNSFailoverRelay(listenPort: 0, maximumTCPSessions: 64, serverEndpoint: { _ in
            DNSFailoverEndpoint(host: "127.0.0.1", port: networkPort)
        })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(name)-\(UUID().uuidString)", isDirectory: true)
        let machine = FakeMachine(resolverDirectory: scratch, dnsRelay: relay)
        defer {
            relay.stop()
            do { try FileManager.default.removeItem(at: scratch) } catch { fputs("scratch kept at \(scratch.path)\n", stderr) }
        }
        do {
            try await body(Rig(machine: machine, relay: relay, conduit: conduit, network: network), check, &notes)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }
        if assertions.contains(where: { !$0.passed }) { notes += machine.dnsEntryOutcomes.map(\.logLine) }
        return result(name, began: began, assertions: assertions, notes: notes)
    }

    private static func result(_ name: String, began: Date, assertions: [ScenarioAssertion], notes: [String]) -> ScenarioResult {
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }

    // MARK: - An install from before 0082

    /// The servers an older version replaced go back in every location, once, after the entry is up, whatever stops it on the way.
    @RuntimeActor
    static func putsReplacedServersBack() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []
        let loopback = NetworkSettingValue.list(["127.0.0.1"])
        let mac = try await DaemonMac()
        // Another resolver answers on port 53 at each launch, so launch recovery leaves the settings to the DNS Start.
        mac.dnsProbe = FakeDNSProbe(answering: [53])
        // With the system proxy off, every write below is a DNS one.
        try PlatformConfigPersistence.save(
            PlatformIntegrationConfig(manageSystemProxy: false, manageEnvironmentVariables: false, manageSystemDNS: true), in: mac.environment
        )
        func service(_ location: String, _ id: String, _ name: String, _ servers: NetworkSettingValue) -> LocationServiceSettings {
            LocationServiceSettings(locationID: location, serviceID: id, name: name, enabled: true, proxies: [:],
                                    dns: ["ServerAddresses": servers])
        }
        let home = try mac.locations.snapshot().activeLocationID
        let away = "77777777-7777-7777-7777-777777777777"
        mac.locations.edit {
            $0.services.append(service(home, "88888888-8888-8888-8888-888888888888", "Ethernet", .list(["192.0.2.2"])))
        }
        let own = try mac.locations.snapshot().services.map(\.dns)
        try mac.replaceDNSAsBefore0082()
        // That version died, and the user went to another location. The Ethernet there has the user's own resolver, which no Conduit wrote.
        mac.locations.edit {
            $0.services.append(service(away, "99999999-9999-9999-9999-999999999999", "Wi-Fi", .list(["192.0.2.3"])))
            $0.services.append(service(away, "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "Ethernet", loopback))
            $0.activeLocationID = away
        }
        let replaced = try mac.locations.snapshot()
        let records = try Data(contentsOf: mac.environment.platformStateFile)
        check("the old version left both services of the first location on 127.0.0.1", own.count == 2
            && replaced.services.prefix(2).allSatisfy { $0.dns["ServerAddresses"] == loopback })

        func servers() throws -> [NetworkSettingValue?] { try mac.locations.snapshot().services.map { $0.dns["ServerAddresses"] } }
        func restored() throws -> Bool {
            let now = try mac.locations.snapshot().services
            return now.prefix(2).map(\.dns) == own && Array(now.dropFirst(2)) == Array(replaced.services.dropFirst(2))
        }
        func recorded() -> Bool { PlatformStateJournal(fileURL: mac.environment.platformStateFile).hasRecords(for: .systemDNS) }
        var confirmed = true
        func launch(_ body: (RuntimeHost) async throws -> Void) async throws {
            let host = try await mac.launch()
            try await host.startRuntime()
            await host.settleObserverDeliveries()
            try await body(host)
            await host.stopRuntime()
            let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
            let flushed = await host.flushEvents().allConfirmed
            confirmed = confirmed && settled == .settled && flushed
        }

        do {
            // The helper dies before the first write.
            let entryAtFirstWrite = NIOLockedValueBox<Bool?>(nil)
            let machine = mac.machine
            mac.locations.beforeNextWrite { entryAtFirstWrite.withLockedValue { $0 = machine.dnsEntryStore.ownKey != nil } }
            mac.locations.refuseWrites(true)
            try await launch { _ in
                check("the entry is up before the first write", entryAtFirstWrite.withLockedValue { $0 } == true)
                check("a restore that cannot land leaves the settings and their records", try servers() == replaced.services.map { $0.dns["ServerAddresses"] } && recorded())
                check("and DNS works through the entry", mac.hasConduitDNS)
                mac.locations.refuseWrites(false)
            }

            // Conduit dies with one service written, and its records as they were.
            mac.locations.edit { $0.services = replaced.services; $0.services[1].dns = own[1] }
            try records.write(to: mac.environment.platformStateFile)
            try await launch { _ in
                check("the next start puts back what a crash left", try restored())
                check("and releases every record", !recorded())
            }

            // It dies once more, after the last write and before the records went.
            try records.write(to: mac.environment.platformStateFile)
            try await launch { _ in check("records of a restore that landed change nothing", try restored() && !recorded()) }

            let writes = mac.locations.committedWrites
            mac.locations.edit { $0.services[0].dns["ServerAddresses"] = .list(["192.0.2.77"]) }
            try await launch { _ in
                check("a later start writes no DNS server again", try servers()[0] == .list(["192.0.2.77"]) && mac.hasConduitDNS)
            }
            check("nor anything else in the network settings", mac.locations.committedWrites == writes)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
            confirmed = false
        }
        check("every host settled and flushed", confirmed)
        mac.end(confirmed: confirmed, notes: &notes)
        return result("dns-entry-puts-servers-back", began: began, assertions: assertions, notes: notes)
    }
}
