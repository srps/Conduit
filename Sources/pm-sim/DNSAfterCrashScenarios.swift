// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import Foundation
import HelperSupport
import NIOPosix
import PlatformMac
import ProxyKernel

/// Decision 0077: port 53 keeps answering after Conduit dies. The helper's own policy and relay run here, with a real process
/// as Conduit's stand-in and a real exit watch; only the machine's settings and the network's servers are fakes on loopback.
enum DNSAfterCrashScenarios {
    private static let name = "public.example"
    private static let conduitIP = "198.51.100.1"
    private static let homeIP = "198.51.100.2"
    private static let cafeIP = "198.51.100.3"
    private static let manualIP = "198.51.100.4"
    private static let homeServer = "192.0.2.53"
    private static let cafeServer = "192.0.2.54"
    private static let manualServer = "192.0.2.55"

    /// A process that stands for Conduit, so its death is the kernel's own report.
    private final class Owner {
        private let process = Process()
        var pid: pid_t { process.processIdentifier }

        init() throws {
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["120"]
            try process.run()
        }

        func kill() { Darwin.kill(pid, SIGKILL) }
        deinit { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
    }

    private final class Rig {
        let machine: FakeMachine
        let relay: SystemDNSRelay
        let conduit: StandInDNSServer
        let home: StandInDNSServer
        let cafe: StandInDNSServer
        let manual: StandInDNSServer
        private let queue = kqueue()
        private let watch: OwnerExitWatch

        init(machine: FakeMachine, relay: SystemDNSRelay, conduit: StandInDNSServer, home: StandInDNSServer,
             cafe: StandInDNSServer, manual: StandInDNSServer) {
            (self.machine, self.relay, self.conduit) = (machine, relay, conduit)
            (self.home, self.cafe, self.manual) = (home, cafe, manual)
            watch = OwnerExitWatch(queue: queue)
        }

        deinit { close(queue) }

        /// Lookups that reached any server but Conduit's.
        var reachedTheNetwork: Int { home.total + cafe.total + manual.total }

        func start(as owner: Owner, manualServers: [String] = []) throws -> Bool {
            let watched = follow(owner)
            try machine.execute(.startDNSRelay, values: HelperDNSRelayStart(port: conduit.port, manualServers: manualServers).values)
            return watched
        }

        /// The owner makes the helper's next calls, and its exit is watched.
        func follow(_ owner: Owner) -> Bool {
            machine.callerPID = owner.pid
            return watch.watch(owner.pid) == .watching
        }

        /// Kills the owner and does what the helper's loop does with the kernel's report.
        func crash(_ owner: Owner) throws {
            owner.kill()
            var event = kevent()
            var limit = timespec(tv_sec: 10, tv_nsec: 0)
            guard kevent(queue, nil, 0, &event, 1, &limit) == 1, pid_t(event.ident) == owner.pid, watch.took(exitOf: owner.pid) else {
                throw ScenarioExecutionError(message: "the kernel did not report the exit of pid \(owner.pid) within 10 s")
            }
            machine.ownerExited(owner.pid)
        }

        func ask(_ domain: String = DNSAfterCrashScenarios.name, over transport: DNSFailoverTransport = .udp, timeout: Int = 5) async throws -> [UInt8]? {
            guard let port = relay.listeningPort else { return nil }
            let query = DNSWireFormat.buildQuery(domain: domain, txID: UInt16.random(in: 1...UInt16.max))
            switch transport {
            case .udp: return try await DNSProbe.overUDP(query: query, port: port, timeout: timeout)
            case .tcp: return try await DNSProbe.overTCP(query: query, port: port, timeout: timeout)
            }
        }

        func lookup(over transport: DNSFailoverTransport = .udp, timeout: Int = 5) async throws -> String? {
            try await ask(over: transport, timeout: timeout).flatMap(DNSWireFormat.firstIPv4Answer)?.ip
        }

        func bothAnswer(_ ip: String) async throws -> Bool {
            let udp = try await lookup(over: .udp)
            let tcp = try await lookup(over: .tcp)
            return udp == ip && tcp == ip
        }

        func join(_ service: String, servers: [String]?) {
            machine.vpnDNSStore.setTunnel(service, .init(dns: servers.map { ["ServerAddresses": .strings($0)] }))
            machine.vpnDNSStore.primary = service
        }
    }

    /// The owner's death, and what never happens while it lives.
    static func crash() async throws -> ScenarioResult {
        try await run("dns-after-crash") { rig, check, notes in
            let first = try Owner(), second = try Owner()
            let conduitPort = rig.conduit.port
            check("the first Conduit's exit can be watched", try rig.start(as: first))
            check("lookups go through Conduit over UDP and TCP", try await rig.bothAnswer(conduitIP))

            rig.conduit.silent = true
            let silentUDP = try await rig.lookup(over: .udp, timeout: 2)
            let silentTCP = try await rig.lookup(over: .tcp, timeout: 2)
            check("a silent Conduit's lookups wait for it", silentUDP == nil && silentTCP == nil)
            rig.conduit.silent = false
            check("and none reached the network's server", rig.reachedTheNetwork == 0)

            check("a second Conduit takes the relay over", try rig.start(as: second))
            try rig.crash(first)
            check("the first one's exit changes nothing for it", try await rig.bothAnswer(conduitIP) && rig.reachedTheNetwork == 0)

            await rig.conduit.stop()
            let refused = try await rig.lookup(over: .udp, timeout: 2)
            check("a forwarder that is down while its Conduit lives sends nothing to the network", refused == nil && rig.reachedTheNetwork == 0)

            let began = ContinuousClock.now
            try rig.crash(second)
            let answer = try await rig.lookup(over: .udp)
            let gap = ContinuousClock.now - began
            check("once it is gone the network's own server answers", answer == homeIP)
            check("within a second of the kill", gap < .seconds(1))
            check("over TCP too", try await rig.lookup(over: .tcp) == homeIP)
            notes.append("kill to first answer: \(gap)")

            let probeUDP = try await rig.ask(DNSWireFormat.forwarderProbeDomain, over: .udp, timeout: 1)
            let probeTCP = try await rig.ask(DNSWireFormat.forwarderProbeDomain, over: .tcp, timeout: 1)
            check("nothing answers Conduit's probe name, so nothing takes the relay for Conduit", probeUDP == nil && probeTCP == nil)
            check("the status still says the target refuses", try rig.machine.dnsRelayStatus() == .relaying(targetPort: conduitPort, target: .refused))
        }
    }

    /// The helper, or the Mac, restarts.
    static func restarts() async throws -> ScenarioResult {
        try await run("dns-after-crash-restarts") { rig, check, _ in
            let owner = try Owner()
            _ = try rig.start(as: owner)
            rig.machine.killHelper()
            check("a dead helper answers nothing", rig.relay.listeningPort == nil)
            rig.machine.startHelper()
            check("its restart goes back to a Conduit that still runs, with no start sent", try await rig.bothAnswer(conduitIP))
            check("and none of its lookups reached the network", rig.reachedTheNetwork == 0)
            check("the VPN override's relay is back as well", rig.machine.vpnDNSRelay.listeningPort != nil)

            try rig.crash(owner)
            check("after the crash the network's server answers", try await rig.bothAnswer(homeIP))
            rig.machine.killHelper()
            rig.machine.startHelper()
            check("a helper that restarts in the gap answers without Conduit", try await rig.bothAnswer(homeIP))

            rig.machine.killHelper()
            rig.machine.vpnDNSStore.primary = nil
            rig.machine.startHelper()
            check("a Mac that starts before its network has no answer yet", try await rig.lookup(timeout: 1) == nil)
            rig.join("home", servers: [homeServer])
            check("and has one once the network is up", try await rig.bothAnswer(homeIP))

            let next = try Owner()
            _ = try rig.start(as: next)
            check("the next start returns the relay to Conduit", try await rig.bothAnswer(conduitIP))
            try rig.machine.execute(.stopDNSRelay, values: [])
            try rig.crash(next)
            check("an exit after a Stop starts nothing", rig.relay.listeningPort == nil)
            rig.machine.killHelper()
            rig.machine.startHelper()
            check("nor does the helper's next start", rig.relay.listeningPort == nil && rig.machine.relayRecord.stored == .none)
        }
    }

    /// Which servers answer after a crash.
    static func networks() async throws -> ScenarioResult {
        try await run("dns-after-crash-networks") { rig, check, _ in
            let owner = try Owner()
            _ = try rig.start(as: owner, manualServers: [manualServer])
            try rig.crash(owner)
            check("the network's own server comes before one set by hand", try await rig.bothAnswer(homeIP) && rig.manual.total == 0)
            rig.join("cafe", servers: ["127.0.0.1", cafeServer])
            check("another network's server answers after a move, and loopback is never asked", try await rig.bothAnswer(cafeIP))
            rig.join("wired", servers: nil)
            check("a network that names no server gets the one set by hand", try await rig.bothAnswer(manualIP))
            rig.machine.killHelper()
            rig.machine.startHelper()
            check("which the helper still knows after a restart", try await rig.bothAnswer(manualIP))
            rig.machine.vpnDNSStore.failsVPNRead = true
            rig.join("home", servers: [homeServer])
            check("settings that cannot be read keep the last servers", try await rig.bothAnswer(manualIP))
            rig.machine.vpnDNSStore.failsVPNRead = false
            rig.machine.tickDNSRelay()
            check("until a tick reads them", try await rig.bothAnswer(homeIP))
        }
    }

    /// Launch recovery meets a relay that answers without Conduit, and still puts the settings back.
    static func nextLaunch() async throws -> ScenarioResult {
        try await run("dns-after-crash-next-launch") { rig, check, _ in
            let home = "11111111-1111-1111-1111-111111111111"
            let service = LocationServiceSettings(
                locationID: home, serviceID: "33333333-3333-3333-3333-333333333333", name: "Wi-Fi", enabled: true,
                proxies: [:], dns: ["ServerAddresses": .list([manualServer])]
            )
            // Listed first, with as many servers as the helper keeps.
            let unplugged = LocationServiceSettings(
                locationID: home, serviceID: "44444444-4444-4444-4444-444444444444", name: "Ethernet", enabled: true,
                proxies: [:], dns: ["ServerAddresses": .list((1...4).map { "203.0.113.20\($0)" })]
            )
            let settings = FakeNetworkLocationStore(snapshot: .init(
                activeLocationID: home, services: [unplugged, service], primaryServiceID: service.serviceID
            ))
            let journalFile = FileManager.default.temporaryDirectory.appendingPathComponent("pm-dns-after-crash-\(UUID().uuidString).json")
            defer {
                do { try FileManager.default.removeItem(at: journalFile) } catch { fputs("journal kept at \(journalFile.path)\n", stderr) }
            }
            /// Each launch is a Conduit with nothing in memory.
            func launch() -> SystemDNSManager {
                let journal = PlatformStateJournal(fileURL: journalFile)
                return SystemDNSManager(
                    privilegeClient: rig.machine, journal: journal, resolverLiveness: { _ in .inconclusive }, relayRecheckPause: { _ in },
                    locationRecovery: LocationSettingsRecovery(store: settings, journal: journal, emit: { _ in })
                )
            }
            func servers() throws -> NetworkSettingValue? { try settings.snapshot().services[1].dns["ServerAddresses"] }

            let owner = try Owner()
            rig.join("wired", servers: nil)
            check("Conduit's exit can be watched", rig.follow(owner))
            try launch().apply(forwarderPort: rig.conduit.port, logger: nil)
            check("Conduit points DNS at the relay", try servers() == .list(["127.0.0.1"]))
            check("and lookups go through it", try await rig.bothAnswer(conduitIP))
            try launch().apply(forwarderPort: rig.conduit.port, logger: nil)
            await rig.conduit.stop()
            try rig.crash(owner)
            check("after the crash the server set by hand answers, not those of an unplugged service", try await rig.bothAnswer(manualIP))

            let next = try Owner()
            _ = rig.follow(next)
            let outcome = launch().restoreIfNeeded(logger: nil)
            check("the next launch reads the refusal and restores", outcome == .restored(.ownerGone(.relayTargetRefused)))
            check("the user's own server is back", try servers() == .list([manualServer]))
            check("and no relay or record is left", rig.relay.listeningPort == nil && rig.machine.relayRecord.stored == .none)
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
        let conduit = try await server(conduitIP), home = try await server(homeIP)
        let cafe = try await server(cafeIP), manual = try await server(manualIP)
        let ports = [homeServer: home.port, cafeServer: cafe.port, manualServer: manual.port]
        // Port 1 on loopback refuses, so a server no scenario names is a failed lookup and never a query that leaves the Mac.
        let relay = SystemDNSRelay(listenPort: try freePort(), maximumTCPSessions: 64, serverEndpoint: { address in
            DNSFailoverEndpoint(host: "127.0.0.1", port: ports[address] ?? 1)
        })
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(name)-\(UUID().uuidString)", isDirectory: true)
        let machine = FakeMachine(resolverDirectory: scratch, systemRelay: relay)
        let rig = Rig(machine: machine, relay: relay, conduit: conduit, home: home, cafe: cafe, manual: manual)
        rig.join("home", servers: [homeServer])
        defer {
            relay.stop()
            do { try FileManager.default.removeItem(at: scratch) } catch { fputs("scratch kept at \(scratch.path)\n", stderr) }
        }
        do {
            try await body(rig, check, &notes)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }
        if assertions.contains(where: { !$0.passed }) { notes += machine.dnsRelayOutcomes.map(\.logLine) }
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }

    /// A port both halves of the relay can bind, and bind again after each change of route.
    private static func freePort() throws -> Int {
        for _ in 0..<LocalDNSForwarder.ephemeralPairAttempts {
            let relay = SystemDNSRelay(listenPort: 0, maximumTCPSessions: 1)
            defer { relay.stop() }
            if try relay.serveConduit(port: 1) == nil, let port = relay.listeningPort { return port }
        }
        throw ScenarioExecutionError(message: "no loopback port was free on both UDP and TCP")
    }
}
