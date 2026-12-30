// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import NIOPosix
import PlatformMac
import ProxyAuth
import ProxyKernel

/// `pm-sim dns-port-follows-forwarder`, `dns-port-taken` and `dns-intercept-withdrawn` (#451), and `dns-resolver-owners` (#450): what the
/// host publishes about its DNS, through the actual `RuntimeHost` over a scratch root and fakes. The checks read the machine the way a client would find it: the relay's
/// target, the resolver files and the services' DNS servers.
enum DNSPublicationScenarios {
    private static let entryDomain = "corp.example"
    private static let entryFile = "nameserver 192.0.2.53"
    private static let interceptDomain = "intercept.example"

    /// The forwarder rebinds on another port under managed system DNS. Ephemeral ports stand in for the edit, so no check depends on a
    /// port staying free, and a configured port of 0 can never pass for the bound one.
    @RuntimeActor
    static func portFollowsForwarder() async throws -> ScenarioResult {
        let probe = HeldDNSProbe()
        return try await run(
            name: "dns-port-follows-forwarder", platform: PlatformIntegrationConfig(manageDNSResolvers: true, manageSystemDNS: true),
            probe: probe, configure: { $0.dnsInterceptRules = [intercept(interceptDomain)] }
        ) { stage, check in
            try await stage.host.startRuntime()
            let first = stage.boundPort
            check("the relay starts at the bound port", first != nil && stage.relayTarget == first)
            check("the intercept file names the bound port, not the configured 0", stage.file(interceptDomain) == stage.forwarderFile)

            try await stage.reload { $0.dohProviders = ["http://127.0.0.1:9/changed"] }
            let second = stage.boundPort
            check("the edit rebinds the forwarder on another port", second != nil && second != first)
            check("the relay follows the forwarder to its new port", stage.relayTarget == second)
            check("the intercept file follows it too", stage.file(interceptDomain) == stage.forwarderFile)

            let before = stage.relayStarts
            probe.setAlive(false)
            check("a failed health probe restarts the relay", try await eventually { stage.relayStarts > before })
            check("the health probe's restart keeps the relay on the bound port", stage.relayTarget == second)
            probe.setAlive(true)
            check("the pipeline recovers", try await eventually { probe.answeredAliveSinceChange >= 2 })

            // A reading asked for before Manage system DNS went off and on again describes a relay that was stopped since.
            probe.holdNextAsDead()
            check("a probe is out when the switch goes off", try await eventually { probe.isHeld })
            try await stage.switchSystemDNS(on: false)
            check("the switch off stops the relay", !stage.machine.dnsRelayRunning)
            try await stage.switchSystemDNS(on: true)
            check("the switch on starts it at the bound port", stage.machine.dnsRelayRunning && stage.relayTarget == second)
            let settled = stage.relayStarts
            probe.release()
            check("probes of the new run go on", try await eventually { probe.answeredAliveSinceRelease >= 5 })
            check("the late reading restarts nothing", stage.relayStarts == settled)

            _ = await stage.host.stopDNS()
            check("a DNS Stop restores the service's servers and stops the relay",
                  stage.serviceDNS == Stage.ownServers && !stage.machine.dnsRelayRunning)
        }
    }

    /// A DNS port edit onto a port another process holds, under managed system DNS. The forwarder goes back to the port it had, which the
    /// relay and the intercept file name, and says why. The next edit is a normal one.
    @RuntimeActor
    static func portTaken() async throws -> ScenarioResult {
        let holder = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        defer { holder.close(promise: nil) }
        guard let taken = holder.localAddress?.port else { throw ScenarioExecutionError(message: "the held port has no address") }
        return try await run(
            name: "dns-port-taken", platform: PlatformIntegrationConfig(manageDNSResolvers: true, manageSystemDNS: true),
            probe: HeldDNSProbe(), configure: { $0.dnsInterceptRules = [intercept(interceptDomain)] }
        ) { stage, check in
            try await stage.host.startRuntime()
            let first = stage.boundPort
            try await stage.reload { $0.dnsForwarderPort = taken }
            let shown = try await stage.shownDNSError()
            check("DNS still runs, on the port it had", first != nil && stage.host.status().dnsRunState == ModuleRunState.running.rawValue && stage.boundPort == first)
            check("the relay and the intercept file name that port",
                  stage.machine.dnsRelayRunning && stage.relayTarget == first && stage.file(interceptDomain) == stage.forwarderFile)
            check("the status names both ports",
                  shown?.contains("port \(taken) ") == true && shown?.contains("port \(first ?? 0):") == true)
            check("the refusal is one event", try await stage.recorded("dns.port_refused", "port=\(taken) kept=\(first ?? 0)"))

            try await stage.reload { $0.dnsForwarderPort = 0 }
            let cleared = try await stage.shownDNSError() == nil
            check("the next edit takes effect and clears the notice",
                  cleared && stage.host.status().dnsRunState == ModuleRunState.running.rawValue && stage.relayTarget == stage.boundPort)
        }
    }

    /// Only resolver files bring an intercepted name to Conduit here, and nothing can listen at the intercept address. The file must stay:
    /// without it the system's own servers would send the client direct, which strict mode forbids.
    @RuntimeActor
    static func withdrawnInterceptFile() async throws -> ScenarioResult {
        // Loopback, but no interface has it, so the listener cannot bind.
        let address = "127.99.99.99"
        return try await run(
            name: "dns-intercept-withdrawn", platform: PlatformIntegrationConfig(manageDNSResolvers: true), probe: HeldDNSProbe(),
            configure: {
                $0.strictMode = true
                $0.transparentProxyIP = address
                $0.dnsInterceptRules = [DNSInterceptRule(pattern: "*.\(interceptDomain)", interceptIP: address, enabled: true)]
            }
        ) { stage, check in
            @RuntimeActor func answer() async throws -> [UInt8]? {
                guard let port = stage.boundPort else { return nil }
                let query = DNSWireFormat.buildQuery(domain: "api.\(interceptDomain)", txID: 0x4511, qtype: 1)
                return try await DNSBurstClient.ask([query], port: port, group: MultiThreadedEventLoopGroup.singleton).first
            }
            try await stage.host.startRuntime()
            check("the withdrawal is reported",
                  try await stage.recorded("transparent_proxy.unavailable", "host=\(address) reason=bind_failed"))
            check("the intercept file still names the forwarder", stage.file(interceptDomain) != nil && stage.file(interceptDomain) == stage.forwarderFile)
            let refused: [UInt8] = [127, 99, 99, 99]
            // Off the VPN strict mode lets traffic go direct, so the rule applies once the VPN is up.
            stage.vpn.emit(.connected)
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            var strict = try await answer()
            while strict?.suffix(4) != refused[...], ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
                strict = try await answer()
            }
            check("in strict mode the name stays at the address that refuses it", strict?.suffix(4) == refused[...])

            try await stage.reload { $0.strictMode = false }
            check("out of strict mode the file stays", stage.file(interceptDomain) == stage.forwarderFile)
            let open = try await answer()
            check("and the name resolves as if no rule matched", open != nil && open?.suffix(4) != refused[...])
            _ = await stage.host.stopDNS()
            check("a DNS Stop removes the file", stage.file(interceptDomain) == nil)
        }
    }

    /// Entry files belong to the running proxy under a connected VPN, intercept files to the running DNS module. A domain that is both
    /// has one file: the intercept's while DNS serves it, the entry's otherwise.
    @RuntimeActor
    static func resolverOwners() async throws -> ScenarioResult {
        try await run(
            name: "dns-resolver-owners", platform: PlatformIntegrationConfig(manageDNSResolvers: true), probe: HeldDNSProbe(),
            configure: {
                $0.dnsEntries = [DomainDNSEntry(domain: entryDomain, servers: ["192.0.2.53"])]
                $0.dnsInterceptRules = [intercept(interceptDomain)]
            }
        ) { stage, check in
            @RuntimeActor func files(_ entry: String?, _ rule: String?) -> Bool {
                stage.file(entryDomain) == entry && stage.file(interceptDomain) == rule
            }
            try await stage.host.startRuntime()
            stage.vpn.emit(.connected)
            check("with everything up both files exist", try await eventually { files(entryFile, stage.forwarderFile) })

            _ = await stage.host.stopProxy()
            check("a proxy Stop withdraws the entry file and keeps the intercept DNS serves", files(nil, stage.forwarderFile))
            try await stage.reload { $0.dnsEntries[0].servers = ["192.0.2.54"] }
            check("an entry edited while only DNS runs is not written", files(nil, stage.forwarderFile))
            try await stage.reload { $0.dnsEntries[0].servers = ["192.0.2.53"] }

            _ = try await stage.host.startProxy(conditionalDNS: false)
            check("the next proxy Start writes the entry file", try await eventually { files(entryFile, stage.forwarderFile) })
            _ = await stage.host.stopDNS()
            check("a DNS Stop withdraws the intercept and keeps the entry", files(entryFile, nil))

            // The same domain on both sides.
            _ = try await stage.host.startDNS()
            try await stage.reload { $0.dnsInterceptRules.append(intercept(entryDomain)) }
            check("a shared domain is the intercept's while DNS serves it", stage.file(entryDomain) == stage.forwarderFile)
            stage.vpn.emit(.disconnected(reason: .userInitiated))
            stage.vpn.emit(.connected)
            await stage.host.settleObserverDeliveries()
            check("a VPN drop and reconnect leave it with the intercept", stage.file(entryDomain) == stage.forwarderFile)
            stage.vpn.emit(.disconnected(reason: .userInitiated))
            await stage.host.settleObserverDeliveries()
            check("a VPN drop alone leaves it with the intercept", stage.file(entryDomain) == stage.forwarderFile)
            stage.vpn.emit(.connected)
            await stage.host.settleObserverDeliveries()
            _ = await stage.host.stopDNS()
            check("a DNS Stop gives it back to the entry", files(entryFile, nil))
            _ = try await stage.host.startDNS()
            check("a DNS Start takes it again", stage.file(entryDomain) == stage.forwarderFile)
            try await stage.reload { $0.dnsInterceptRules[1].enabled = false }
            check("disabling the rule gives it back to the entry", files(entryFile, stage.forwarderFile))
            try await stage.reload { $0.dnsInterceptRules[1].enabled = true }
            stage.machine.privilege.failingDomains = [entryDomain]
            _ = await stage.host.stopDNS()
            stage.machine.privilege.failingDomains = []
            check("a refused return to the entry is owed to the split-DNS repair",
                  try await stage.recorded("platform.split_dns_failed", "operation=apply source=stop"))
            stage.vpn.emit(.disconnected(reason: .userInitiated))
            stage.vpn.emit(.connected)
            await stage.host.settleObserverDeliveries()
            check("the next entry write puts it back", files(entryFile, nil))
            _ = try await stage.host.startDNS()
            _ = await stage.host.stopProxy()
            check("a proxy Stop leaves the shared domain with the intercept", stage.file(entryDomain) == stage.forwarderFile)
            _ = await stage.host.stopDNS()
            check("with both modules down no file is left", files(nil, nil))
        }
    }

    private static func intercept(_ domain: String) -> DNSInterceptRule {
        DNSInterceptRule(pattern: "*.\(domain)", interceptIP: "127.0.0.1", enabled: true)
    }

    @RuntimeActor
    private static func eventually(_ condition: @RuntimeActor () -> Bool) async throws -> Bool {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        return condition()
    }

    // MARK: - Harness

    @RuntimeActor
    private final class Stage {
        static let ownServers = NetworkSettingValue.list(["192.0.2.1"])
        let host: RuntimeHost
        let machine: FakeMachine
        let vpn: FakeVPNStatusObserver
        private let environment: RuntimeEnvironment
        private let locations: FakeNetworkLocationStore
        private var config: ProxyConfig
        private var platform: PlatformIntegrationConfig
        /// One per host.
        private var clients: RuntimeInMemoryClients?

        init(host: RuntimeHost, machine: FakeMachine, vpn: FakeVPNStatusObserver, environment: RuntimeEnvironment,
             locations: FakeNetworkLocationStore, config: ProxyConfig, platform: PlatformIntegrationConfig) {
            self.host = host
            self.machine = machine
            self.vpn = vpn
            self.environment = environment
            self.locations = locations
            self.config = config
            self.platform = platform
        }

        var boundPort: Int? { host.status().bindings.dnsPort }
        var relayStarts: Int { machine.privilege.commands(matching: .startDNSRelay).count }
        var relayTarget: Int? { machine.privilege.commands(matching: .startDNSRelay).last?.first.flatMap { Int($0) } }
        var serviceDNS: NetworkSettingValue? { try? locations.snapshot().services[0].dns["ServerAddresses"] }
        var forwarderFile: String? { boundPort.map { "nameserver 127.0.0.1\nport \($0)" } }
        func file(_ domain: String) -> String? { machine.resolverFile(for: domain) }

        /// The DNS error the app and `pmctl` are shown.
        func shownDNSError() async throws -> String? {
            let clients = try self.clients ?? host.makeInMemoryControlClient(profile: .inProcessApp())
            self.clients = clients
            return try await clients.control.readSnapshot(deadline: .after(.seconds(10), from: ContinuousClock.now)).dnsError
        }

        func recorded(_ event: String, _ detail: String) async throws -> Bool {
            _ = await host.flushEvents()
            return try String(contentsOf: environment.eventsFile, encoding: .utf8).split(separator: "\n")
                .contains { $0.contains(event) && $0.contains(detail) }
        }

        func reload(_ edit: (inout ProxyConfig) -> Void) async throws {
            // A module Stop saves its own disable, so the edit starts from the file.
            config = try ProxyConfigPersistence.load(in: environment, allowMissing: false)
            edit(&config)
            try ProxyConfigPersistence.save(config, in: environment)
            try await adopt()
        }

        func switchSystemDNS(on: Bool) async throws {
            platform.manageSystemDNS = on
            try PlatformConfigPersistence.save(platform, in: environment)
            try await adopt()
        }

        private func adopt() async throws {
            let decision = await host.reloadConfiguration()
            guard case .adopted = decision else { throw ScenarioExecutionError(message: "the reload was not adopted: \(decision)") }
        }
    }

    @RuntimeActor
    private static func run(
        name: String, platform: PlatformIntegrationConfig, probe: HeldDNSProbe, configure: (inout ProxyConfig) -> Void,
        _ body: @RuntimeActor (Stage, (String, Bool) -> Void) async throws -> Void
    ) async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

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
        config.upstreams = [upstream.proxy]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = []
        config.dohProviders = ["http://127.0.0.1:9/dns-query"]
        // Loopback itself, so the transparent proxy binds without the alias only the helper can create.
        config.transparentProxyEnabled = true
        config.transparentProxyIP = "127.0.0.1"
        config.transparentProxyPort = 0
        configure(&config)
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(platform, in: environment)

        let location = "55555555-5555-5555-5555-555555555555"
        let locations = FakeNetworkLocationStore(snapshot: .init(activeLocationID: location, services: [
            LocationServiceSettings(locationID: location, serviceID: "66666666-6666-6666-6666-666666666666", name: "Wi-Fi",
                                    enabled: true, proxies: [:], dns: ["ServerAddresses": Stage.ownServers]),
        ]))
        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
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
                connectivityProbe: .injected(SimulatedUpstreams.unreachable),
                portHolderProbe: FakeListenerPortHolderProbe(),
                loopbackPortProbe: FakeLoopbackPortProbe().liveness(port:),
                commandRunner: { try machine.run($0, $1) },
                dnsProbe: probe.liveness(onPort:),
                relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(),
                networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in locations },
                vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: FakePushedResolverObserver(),
                managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(),
                ciscoProfiles: FakeCiscoProfileDirectory(),
                wake: FakeSystemWakeObserver(),
                homeDirectory: home,
                resolverDirectory: machine.resolverDirectory.path,
                stateFiles: StateFileAccess.operatingSystem()
            ),
            dnsHealthProbeInterval: .milliseconds(20)
        )

        do {
            try await body(Stage(host: host, machine: machine, vpn: vpn, environment: environment, locations: locations,
                                 config: config, platform: platform), check)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }
        probe.release()

        await host.stopRuntime()
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        session = nil
        if settled == .settled, flush.allConfirmed, releaseFailures.withLockedValue({ $0 }) == 0 {
            do { try FileManager.default.removeItem(at: scratch) } catch { notes.append("scratch kept at \(scratch.path): \(error.localizedDescription)") }
        } else {
            notes.append("shutdown not confirmed: scratch kept at \(scratch.path)")
        }
        notes.append("the owned upstream accepted \(upstream.accepted) connections")
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }
}

/// The port 53 probe, scripted. One call can be held and then answered dead, as a probe that began before the relay it asked about went.
private final class HeldDNSProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var alive = true
    private var armed = false
    private var held = false
    private var released = false
    private var aliveSinceChange = 0
    private var aliveSinceRelease = 0

    var isHeld: Bool { lock.withLock { held } }
    var answeredAliveSinceChange: Int { lock.withLock { aliveSinceChange } }
    var answeredAliveSinceRelease: Int { lock.withLock { aliveSinceRelease } }

    func setAlive(_ value: Bool) { lock.withLock { alive = value; aliveSinceChange = 0 } }
    func holdNextAsDead() { lock.withLock { armed = true } }

    /// Idempotent, so the scenario's exit can release a hold a failed check left behind.
    func release() {
        let first = lock.withLock { () -> Bool in
            defer { released = true; armed = false }
            return !released
        }
        if first { gate.signal() }
    }

    func liveness(onPort port: Int) -> LoopbackLiveness {
        let park = lock.withLock { () -> Bool in
            guard armed else { return false }
            armed = false
            held = true
            return true
        }
        if park {
            _ = gate.wait(timeout: .now() + 10)
            return .notLive
        }
        return lock.withLock {
            guard alive else { return .notLive }
            aliveSinceChange += 1
            if released { aliveSinceRelease += 1 }
            return .live
        }
    }
}
