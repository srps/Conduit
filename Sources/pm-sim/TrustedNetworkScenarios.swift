// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import PlatformMac
import ProxyAuth
import ProxyKernel

enum TrustedNetworkScenarios {
    private static let officeServer = "10.0.0.53"
    private static let otherServer = "192.0.2.53"
    private static let proxyName = "proxy.corp.example"
    private static let answer = "127.0.0.1"
    private static let probeHost = "tnd.corp.example"
    private static let pin = String(repeating: "5e", count: 32)

    /// No VPN, DoH never answers, and the network's own server knows the upstream's name (decision 0058). Untrusted,
    /// the name is refused as decision 0050 refuses it. Trusted by the user's entry, then by a configuration profile's,
    /// it resolves through the network's server and the answered address reaches the upstream. Another network,
    /// with different servers, stays refused. The first refusal on each network sends one test query to its server;
    /// the answer reaches no client, and the snapshot offers the network for trust until the user says Never. A
    /// profile's entry with an HTTPS probe trusts the network only once the probe passed (decision 0058 items 9, 11).
    /// After a wake on the trusted network, a public name waits on DoH first; with `dns.trustedNetworkDNSFirstAfterWake`
    /// on, which restarts nothing, it is asked of the network's server first and DoH is not asked (item 12).
    @RuntimeActor
    /// With `following` false, `dns.followVPNResolvers` is off, which must not change any of it (decision 0059).
    static func proxyNamesViaTrustedNetwork(following: Bool = true) async throws -> ScenarioResult {
        let name = following ? "dns-proxy-names-via-trusted-network" : "dns-proxy-names-via-trusted-network-not-following"
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

        let group = MultiThreadedEventLoopGroup.singleton
        let office = CountingDNSServer(domain: proxyName, ip: answer)
        try await office.start(group: group)
        ScenarioCleanup.register { await office.stop() }
        let other = CountingDNSServer(domain: proxyName, ip: answer)
        try await other.start(group: group)
        ScenarioCleanup.register { await other.stop() }
        let doh = try await HangingListener.open(group: group)
        ScenarioCleanup.register { await doh.close() }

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
        config.upstreams = [UpstreamProxy(name: "Office proxy", host: proxyName, port: upstream.port, priority: 0)]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = []
        config.dns.followVPNResolvers = following
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: environment)

        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
        let pushed = FakePushedResolverObserver()
        let managed = FakeManagedPreferences()
        let probe = FakeTrustedNetworkProbe()
        let cisco = FakeCiscoProfileDirectory()
        let wake = FakeSystemWakeObserver()
        var tuning = DNSForwarderTuning()
        let endpoints = [officeServer: office.port, otherServer: other.port]
        tuning.internalServerEndpoint = { server in ("127.0.0.1", endpoints[server] ?? 9) }
        tuning.dohRequestTimeout = 0.5
        tuning.networkResolverTimeout = .milliseconds(500)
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
                dnsProbe: FakeDNSProbe().liveness(onPort:),
                relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(),
                networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in nil },
                vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: pushed,
                managedPreferences: managed,
                trustProbe: probe, systemNames: NoSystemNameRules(),
                ciscoProfiles: cisco,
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
            let control = clients.control
            func snapshot() async throws -> ControlRuntimeSnapshot {
                try await control.readSnapshot(deadline: .after(.seconds(30), from: ContinuousClock.now))
            }
            func settles(_ condition: (ControlRuntimeSnapshot) -> Bool) async throws -> Bool {
                for _ in 0..<1000 {
                    if condition(try await snapshot()) { return true }
                    try await Task.sleep(for: .milliseconds(10))
                }
                return false
            }
            // A trusted-network edit restarts the forwarder, on a new ephemeral port, so the port is read per lookup.
            func resolve(_ name: String) async throws -> String? {
                guard let port = host.status().bindings.dnsPort else {
                    throw ScenarioExecutionError(message: "the forwarder has no port")
                }
                let reply = try await DNSProbe.overUDP(
                    query: DNSWireFormat.buildQuery(domain: name, txID: UInt16.random(in: 1 ... .max)), port: port, timeout: 12
                )
                return reply.flatMap(DNSWireFormat.firstIPv4Answer)?.ip
            }
            func reachesTheUpstream(at address: String) async -> Bool {
                let before = upstream.accepted
                do {
                    let channel = try await ClientBootstrap(group: group).connect(host: address, port: upstream.port).get()
                    try await channel.closeFuture.get()
                } catch {
                    notes.append("connect to the answered address failed: \(error)")
                    return false
                }
                return upstream.accepted > before
            }
            func joins(_ servers: [String], domains: [String] = ["corp.example"]) {
                pushed.emit(PushedResolverReading(network: NetworkResolver(
                    serviceID: "wifi", interface: "en0", servers: servers, domains: domains
                )))
            }
            func reload(_ edit: (inout ProxyConfig) -> Void) async throws {
                edit(&config)
                try ProxyConfigPersistence.save(config, in: environment)
                guard case .adopted = await host.reloadConfiguration() else {
                    throw ScenarioExecutionError(message: "the reload was refused")
                }
            }

            vpn.emit(.disconnected(reason: .userInitiated))
            joins([officeServer])
            check("off the VPN the snapshot shows the network's fingerprint and no match", try await settles {
                $0.vpnState == .disconnected(.userInitiated) && $0.networkTrust.servers == [officeServer]
                    && $0.networkTrust.matchedID == nil
            })
            check("untrusted, the proxy's name is refused", try await resolve(proxyName) == nil)
            check("the refusal sends one test query and the snapshot offers the network", try await settles {
                $0.networkTrust.suggested
            } && office.count(proxyName) == 1)
            check("the test's answer never reaches the client", try await resolve(proxyName) == nil)
            check("never a second test in the same network change", office.count(proxyName) == 1)

            let entry = TrustedNetwork(name: "Office", dnsServers: [officeServer], domains: ["corp.example"])
            var pinned = entry
            pinned.name = "Reinstated"
            pinned.httpsProbe = TrustedNetworkProbe(host: probeHost, certificateSHA256: [pin])
            probe.set(.timeout, for: probeHost)
            let releaseOld = probe.holdNext()
            defer { releaseOld() }
            try await reload { $0.dnsTrustedNetworks = [pinned] }
            check("the original probe is in flight", try await settles { _ in probe.recorded.count == 1 })
            try await reload { $0.dnsTrustedNetworks = [] }
            probe.set(.passed, for: probeHost)
            let releaseNew = probe.holdNext()
            defer { releaseNew() }
            try await reload { $0.dnsTrustedNetworks = [pinned] }
            check("restoring the same entry starts its own probe", try await settles { _ in probe.recorded.count == 2 })
            check("the restored entry waits for its own probe", try await snapshot().networkTrust.matchedID == nil)
            releaseOld()
            releaseNew()
            check("the replacement's pass trusts the restored entry (#453)", try await settles { $0.networkTrust.matchedID == pinned.id })

            try await reload { $0.dnsTrustedNetworks = [entry] }
            check("the user's entry matches the network", try await settles {
                $0.networkTrust.matchedID == entry.id && $0.networkTrust.matchedSource == .user
            })
            let dohBefore = doh.accepted
            let resolved = try await resolve(proxyName)
            check("trusted, the prompt is gone", try await !snapshot().networkTrust.suggested)
            check("trusted, the proxy's name resolves through the network's server", resolved == answer && office.count(proxyName) == 2)
            check("DoH is not asked for the proxy's name", doh.accepted == dohBefore)
            check("the answered address reaches the upstream proxy", await reachesTheUpstream(at: resolved ?? "0.0.0.0"))

            joins([otherServer])
            check("on another network the entry no longer matches", try await settles {
                $0.networkTrust.servers == [otherServer] && $0.networkTrust.matchedID == nil
            })
            check("on another network the proxy's name is refused", try await resolve(proxyName) == nil)
            check("the other network is tested once and offered", try await settles { $0.networkTrust.suggested } && other.count(proxyName) == 1)
            try await reload {
                $0.dnsDismissedNetworks = TrustedNetworks.dismissing(
                    NetworkFingerprint(servers: [otherServer], domains: ["corp.example"]), in: $0.dnsDismissedNetworks
                )
            }
            check("Never takes the prompt down", try await settles { !$0.networkTrust.suggested })
            joins([officeServer])
            check("away to the office", try await settles { $0.networkTrust.servers == [officeServer] })
            joins([otherServer])
            check("back on the dismissed network", try await settles { $0.networkTrust.servers == [otherServer] })
            check("a dismissed network is refused and never tested again", try await resolve(proxyName) == nil && other.count(proxyName) == 1)
            check("a dismissed network is not offered", try await !snapshot().networkTrust.suggested)
            joins([otherServer], domains: [])
            check("at home, a network that names no domain", try await settles {
                $0.networkTrust.servers == [otherServer] && $0.networkTrust.domains.isEmpty
            })
            check("at home the proxy's name is refused and never sent to the router", try await resolve(proxyName) == nil
                && other.count(proxyName) == 1)
            try await Task.sleep(for: .milliseconds(200))
            check("at home the network is not offered", try await !snapshot().networkTrust.suggested && other.count(proxyName) == 1)

            try await reload { $0.dnsTrustedNetworks = [] }
            managed.set([ManagedTrustedNetworksReader.trustedNetworksKey: [
                ["Name": "Office (managed)", "DNSServers": [officeServer], "Domains": ["corp.example"]],
            ]])
            joins([officeServer])
            check("the profile's entry matches the network", try await settles { $0.networkTrust.matchedSource == .managed })
            check("trusted by the profile, the proxy's name resolves", try await resolve(proxyName) == answer && office.count(proxyName) == 3)

            probe.set(.pinMismatch, for: probeHost)
            managed.set([ManagedTrustedNetworksReader.trustedNetworksKey: [
                ["Name": "Office (pinned)", "DNSServers": [officeServer], "Domains": ["corp.example"],
                 "HTTPSProbe": ["Host": probeHost, "CertificateSHA256": [pin]]],
            ]])
            joins([otherServer])
            check("away to the other network", try await settles { $0.networkTrust.servers == [otherServer] })
            // The profile may have started a probe on the way out. Count only the one due on return.
            let probesBefore = probe.recorded.count
            joins([officeServer])
            check("a pinned entry's probe runs on the network change", try await settles { _ in probe.recorded.count == probesBefore + 1 })
            check("a pin mismatch leaves the network untrusted", try await settles {
                $0.networkTrust.servers == [officeServer] && $0.networkTrust.matchedID == nil
            })
            check("the probe resolves its host through the network's server", probe.recorded.last?.resolvers == [officeServer])
            probe.set(.passed, for: probeHost)
            joins([otherServer])
            check("away again", try await settles { $0.networkTrust.servers == [otherServer] })
            joins([officeServer])
            check("a passing probe trusts the network", try await settles {
                $0.networkTrust.matchedSource == .managed && $0.networkTrust.servers == [officeServer]
            })
            check("trusted by the pinned entry, the proxy's name resolves", try await resolve(proxyName) == answer)

            // Item 12. The office's server answers NXDOMAIN for a public name, which is an answer all the same.
            func wakes() async throws {
                wake.emitWake()
                try await Task.sleep(for: .milliseconds(200))
            }
            func rcode(_ name: String) async throws -> UInt8? {
                guard let port = host.status().bindings.dnsPort else { throw ScenarioExecutionError(message: "the forwarder has no port") }
                let reply = try await DNSProbe.overUDP(
                    query: DNSWireFormat.buildQuery(domain: name, txID: UInt16.random(in: 1 ... .max)), port: port, timeout: 12
                )
                return reply.map(DNSWireFormat.extractRCode)
            }
            try await wakes()
            let dohBeforeOff = doh.accepted
            _ = try await rcode("off.example")
            check("with the option off, a public name after a wake still asks DoH first", doh.accepted > dohBeforeOff)
            let portBefore = host.status().bindings.dnsPort
            try await reload { $0.dnsTrustedNetworkDNSFirstAfterWake = true }
            check("turning the option on restarts nothing", host.status().bindings.dnsPort == portBefore)
            try await wakes()
            let dohBeforeOn = doh.accepted
            let first = try await rcode("after-wake.example")
            check("after a wake, the trusted network's server answers a public name first", first == 3
                && office.count("after-wake.example") == 1)
            check("and DoH is not asked", doh.accepted == dohBeforeOn)

            // Item 10. Two Cisco clients installed side by side can each supply an office.xml.
            let sites = ["east.corp.example", "west.corp.example"]
            for (directory, site) in zip(SystemCiscoProfileDirectory.directories, sites) {
                cisco.set(directory + "/office.xml", contents: """
                    <AnyConnectProfile><ClientInitialization><AutomaticVPNPolicy>
                    <TrustedDNSDomains>\(site)</TrustedDNSDomains>
                    <TrustedHttpsServerList><TrustedHttpsServer>
                    <Address>\(probeHost)</Address><CertificateHash>\(pin)</CertificateHash>
                    </TrustedHttpsServer></TrustedHttpsServerList>
                    </AutomaticVPNPolicy></ClientInitialization></AnyConnectProfile>
                    """)
            }
            var matches: Set<UUID> = []
            for site in sites {
                joins([otherServer], domains: [site])
                check("the Cisco profile matches \(site)", try await settles {
                    $0.networkTrust.domains == [site] && $0.networkTrust.matchedSource == .cisco
                })
                if let id = try await snapshot().networkTrust.matchedID { matches.insert(id) }
            }
            check("two Cisco directories with the same filename report different matched rows (#474)", matches.count == sites.count)
            notes.append("office server saw \(office.total), other server saw \(other.total), DoH accepted \(doh.accepted)")
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }

        await host.stopRuntime()
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        do {
            let events = try String(contentsOf: environment.eventsFile, encoding: .utf8).split(separator: "\n").map {
                try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0.utf8))
            }
            let details = { (event: String) in events.filter { $0.event == event }.compactMap(\.detail) }
            let changed = details("dns.trusted_network_changed")
            notes.append("dns.trusted_network_changed: \(changed)")
            check("the match is reported with its source", changed.contains("network=Office source=user servers=1 domains=1")
                && changed.contains("network=Office_(managed) source=managed servers=1 domains=1")
                && changed.contains("network=none source=none servers=1 domains=1"))
            let via = details("dns.proxy_host_via_trusted_network")
            notes.append("dns.proxy_host_via_trusted_network: \(via)")
            check("the trusted lookup is reported answered", via.first == "name=\(proxyName) network=Office servers=1 outcome=answered suppressed=0")
            let firstAsks = details("dns.network_first_after_wake")
            notes.append("dns.network_first_after_wake: \(firstAsks)")
            check("the first ask after the wake is reported answered", firstAsks == [
                "name=after-wake.example network=Office_(pinned) servers=1 outcome=answered suppressed=0",
            ])
            check("the option's change is reported", details("config.dns_first_after_wake_changed") == ["enabled=true"])
            check("the profile is reported with counts", details("config.managed_trusted_networks").last == "count=1 dropped=0 user_entries=allowed")
            let probes = details("network.trust_probe")
            notes.append("network.trust_probe: \(probes)")
            check("only the replacement reports for the reinstated entry (#453)",
                  probes.filter { $0.hasPrefix("network=Reinstated ") } == ["network=Reinstated outcome=passed"])
            check("each probe is reported with its outcome", probes.contains("network=Office_(pinned) outcome=pin_mismatch")
                && probes.contains("network=Office_(pinned) outcome=passed"))
            let suggested = details("dns.trusted_network_suggested")
            notes.append("dns.trusted_network_suggested: \(suggested)")
            check("the prompt is reported shown, dismissed, unrelated and suppressed", suggested.filter { $0.hasSuffix("outcome=shown") }.count == 2
                && suggested.contains("servers=1 domains=1 cisco=none outcome=dismissed")
                && suggested.contains("servers=1 domains=1 cisco=none outcome=suppressed")
                && suggested.contains("servers=1 domains=0 cisco=none outcome=unrelated"))
            check("no event carries a network server's address or a pin", !events.contains {
                let detail = $0.detail ?? ""
                return detail.contains(officeServer) || detail.contains(otherServer) || detail.contains(pin.prefix(8))
            })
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
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }

    /// #387: the real `PushedResolverMonitor` over a store that never notifies. A trusted match made on one network stays
    /// while the store moves to another network unnotified; a wake reads the store and drops it, and a settled path
    /// change reads it again and matches the first network afresh.
    @RuntimeActor
    static func trustRefreshedOnWakeAndPath() async throws -> ScenarioResult {
        let name = "dns-trusted-network-refresh-on-wake"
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

        let entry = TrustedNetwork(name: "Office", dnsServers: [officeServer], domains: ["corp.example"])
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [UpstreamProxy(name: "Office proxy", host: "127.0.0.1", port: 9, priority: 0)]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = []
        config.dnsTrustedNetworks = [entry]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: environment)

        func network(_ server: String, domains: [String]) -> [String: Any] { [
            "State:/Network/Service/wifi/DNS": ["ServerAddresses": [server], "SearchDomains": domains] as [String: Any],
            "State:/Network/Service/wifi/IPv4": ["InterfaceName": "en0"] as [String: Any],
            PushedResolverReading.globalIPv4Key: ["PrimaryService": "wifi"] as [String: Any],
        ] }
        let office = network(officeServer, domains: ["corp.example"])
        let store = ScriptedPushedResolverStore(keys: office)
        let monitor = PushedResolverMonitor(calls: store.calls, clock: FakeStoreObserverClock().clock)
        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
        let wake = FakeSystemWakeObserver()
        let path = FakeNetworkPathObserver()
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
                dnsProbe: FakeDNSProbe().liveness(onPort:),
                relayRecheckPause: { _ in },
                networkPath: path,
                networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in nil },
                vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: monitor,
                managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(), systemNames: NoSystemNameRules(),
                ciscoProfiles: FakeCiscoProfileDirectory(),
                wake: wake,
                homeDirectory: home,
                resolverDirectory: machine.resolverDirectory.path,
                stateFiles: StateFileAccess.operatingSystem()
            ),
            networkPathSettle: NetworkPathSettle(interval: .zero) { _ in }
        )

        do {
            try await host.startRuntime()
            let clients = try host.makeInMemoryControlClient(
                limits: try SplitDNSFollowsVPNScenarios.controlLimits(),
                clientFrameLimits: try ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
            )
            func settles(_ condition: (ControlNetworkTrust) -> Bool) async throws -> Bool {
                for _ in 0..<1000 {
                    let trust = try await clients.control.readSnapshot(deadline: .after(.seconds(30), from: ContinuousClock.now)).networkTrust
                    if condition(trust) { return true }
                    try await Task.sleep(for: .milliseconds(10))
                }
                return false
            }

            vpn.emit(.disconnected(reason: .userInitiated))
            check("on the office network the entry matches", try await settles {
                $0.servers == [officeServer] && $0.matchedID == entry.id
            })
            let reads = store.reads
            store.replace(network(otherServer, domains: []))
            try await Task.sleep(for: .milliseconds(200))
            check("with no notification the store is not read and the match goes stale", try await settles {
                $0.servers == [officeServer] && $0.matchedID == entry.id
            } && store.reads == reads)

            wake.emitWake()
            check("a wake reads the store and drops the match", try await settles {
                $0.servers == [otherServer] && $0.matchedID == nil
            })

            store.replace(office)
            path.emit(NetworkPathState(
                status: .satisfied, interfaces: [.init(name: "en0", type: "wifi")], gateways: ["192.0.2.254"],
                supportsIPv4: true, supportsIPv6: false, supportsDNS: true
            ))
            check("a settled path change reads the store and matches the office again", try await settles {
                $0.servers == [officeServer] && $0.matchedID == entry.id
            })
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }

        await host.stopRuntime()
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        do {
            let events = try String(contentsOf: environment.eventsFile, encoding: .utf8).split(separator: "\n").map {
                try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0.utf8))
            }
            let details = { (event: String) in events.filter { $0.event == event }.compactMap(\.detail) }
            let requested = details("dns.network_reading_requested")
            notes.append("dns.network_reading_requested: \(requested)")
            check("each request is reported with its reason", requested.contains("reason=system_wake")
                && requested.contains("reason=network_path"))
            let changed = details("dns.trusted_network_changed")
            notes.append("dns.trusted_network_changed: \(changed)")
            check("the match is reported made, dropped and made again before the stop", Array(changed.prefix(3)) == [
                "network=Office source=user servers=1 domains=1",
                "network=none source=none servers=1 domains=0",
                "network=Office source=user servers=1 domains=1",
            ])
            check("no event carries a network server's address", !events.contains {
                let detail = $0.detail ?? ""
                return detail.contains(officeServer) || detail.contains(otherServer)
            })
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
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }

    /// Decision 0061: with trust-first-after-wake on, a wake withholds the trusted match until the wake's own reading of
    /// the network's DNS lands. The reading is held, so a public name looked up meanwhile waits and never reaches the
    /// previous network's server: woken elsewhere it goes to DoH, woken on the office it is asked of the office first.
    /// With no reading within the bound the hold expires untrusted, and the late reading restores the match.
    @RuntimeActor
    static func trustWithheldAfterWake() async throws -> ScenarioResult {
        let name = "dns-trusted-network-withheld-after-wake"
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }
        var notes: [String] = []

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await NetworkTrustHold().trustInEffect()
        }
        check("a lookup cancelled before the wake cannot use even an open match (#453)", await cancelled.value == false)

        let group = MultiThreadedEventLoopGroup.singleton
        let office = CountingDNSServer(domain: proxyName, ip: answer)
        try await office.start(group: group)
        ScenarioCleanup.register { await office.stop() }
        let publicIP = "203.0.113.7"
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

        let entry = TrustedNetwork(name: "Office", dnsServers: [officeServer], domains: ["corp.example"])
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [UpstreamProxy(name: "Office proxy", host: "127.0.0.1", port: 9, priority: 0)]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = []
        config.dnsTrustedNetworks = [entry]
        config.dnsTrustedNetworkDNSFirstAfterWake = true
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: environment)

        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
        let pushed = FakePushedResolverObserver()
        let wake = FakeSystemWakeObserver()
        var tuning = DNSForwarderTuning()
        tuning.internalServerEndpoint = { server in ("127.0.0.1", server == officeServer ? office.port : 9) }
        tuning.dohRequestTimeout = 2
        tuning.networkResolverTimeout = .milliseconds(500)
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
                dnsProbe: FakeDNSProbe().liveness(onPort:),
                relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(),
                networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in nil },
                vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: pushed,
                managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(), systemNames: NoSystemNameRules(),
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
            func settles(_ condition: (ControlNetworkTrust) -> Bool) async throws -> Bool {
                for _ in 0..<1000 {
                    let trust = try await clients.control.readSnapshot(deadline: .after(.seconds(30), from: ContinuousClock.now)).networkTrust
                    if condition(trust) { return true }
                    try await Task.sleep(for: .milliseconds(10))
                }
                return false
            }
            func reading(_ server: String, domains: [String]) -> PushedResolverReading {
                PushedResolverReading(network: NetworkResolver(serviceID: "wifi", interface: "en0", servers: [server], domains: domains))
            }
            func lookup(_ name: String) -> Task<[UInt8]?, any Error> {
                Task {
                    guard let port = host.status().bindings.dnsPort else { throw ScenarioExecutionError(message: "the forwarder has no port") }
                    return try await DNSProbe.overUDP(
                        query: DNSWireFormat.buildQuery(domain: name, txID: UInt16.random(in: 1 ... .max)), port: port, timeout: 12
                    )
                }
            }
            func wakes() async throws -> Bool {
                wake.emitWake()
                for _ in 0..<500 where !pushed.hasHeldRead { try await Task.sleep(for: .milliseconds(10)) }
                return pushed.hasHeldRead
            }

            vpn.emit(.disconnected(reason: .userInitiated))
            pushed.emit(reading(officeServer, domains: ["corp.example"]))
            check("on the office network the entry matches", try await settles { $0.matchedID == entry.id })
            pushed.holdsRequestedReads = true

            check("a wake asks for a reading of the network's DNS", try await wakes())
            let elsewhere = lookup("elsewhere.example")
            try await Task.sleep(for: .milliseconds(300))
            check("before the wake's reading lands, no lookup reaches the office's server", office.count("elsewhere.example") == 0)
            pushed.completeHeldRead(reading(otherServer, domains: []))
            let elsewhereAnswer = try await elsewhere.value.flatMap(DNSWireFormat.firstIPv4Answer)?.ip
            check("woken elsewhere, the name goes to DoH and the office's server is never asked",
                  elsewhereAnswer == publicIP && office.count("elsewhere.example") == 0)
            check("the match is gone", try await settles { $0.servers == [otherServer] && $0.matchedID == nil })

            pushed.emit(reading(officeServer, domains: ["corp.example"]))
            check("back at the office the entry matches again", try await settles { $0.matchedID == entry.id })
            check("a second wake asks for a reading", try await wakes())
            let atOffice = lookup("at-office.example")
            try await Task.sleep(for: .milliseconds(300))
            check("the lookup waits for the reading", office.count("at-office.example") == 0 && doh.requests(naming: "at-office") == 0)
            pushed.completeHeldRead(nil)
            let atOfficeReply = try await atOffice.value
            check("the unchanged reading restores the match and the office is asked first",
                  atOfficeReply.map(DNSWireFormat.extractRCode) == 3 && office.count("at-office.example") == 1
                      && doh.requests(naming: "at-office") == 0)

            check("a third wake asks for a reading", try await wakes())
            try await Task.sleep(for: .milliseconds(2300))
            let expiredAnswer = try await lookup("expired.example").value.flatMap(DNSWireFormat.firstIPv4Answer)?.ip
            check("past the bound the hold fails closed: DoH answers and the office is not asked",
                  expiredAnswer == publicIP && office.count("expired.example") == 0)
            pushed.completeHeldRead(nil)
            var restored = false
            for attempt in 0..<50 where !restored {
                let late = "late-\(attempt).example"
                let reply = try await lookup(late).value
                restored = reply.map(DNSWireFormat.extractRCode) == 3 && office.count(late) == 1
                if !restored { try await Task.sleep(for: .milliseconds(20)) }
            }
            check("the late reading restores the match", restored)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }

        await host.stopRuntime()
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        do {
            let events = try String(contentsOf: environment.eventsFile, encoding: .utf8).split(separator: "\n").map {
                try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0.utf8))
            }
            let details = { (event: String) in events.filter { $0.event == event }.compactMap(\.detail) }
            let withheld = details("dns.network_trust_withheld")
            let restored = details("dns.network_trust_restored")
            let expired = details("dns.network_trust_hold_expired")
            notes.append("withheld: \(withheld); restored: \(restored); expired: \(expired)")
            check("each wake withholds the office's match", withheld == Array(repeating: "reason=system_wake network=Office", count: 3))
            check("each reading restores trust as it finds the network", restored == [
                "reason=system_wake network=none", "reason=system_wake network=Office", "reason=system_wake network=Office",
            ])
            check("the expiry is reported once with its bound", expired == ["reason=system_wake network=Office waited_ms=2000"])
            check("no event carries a network server's address", !events.contains {
                let detail = $0.detail ?? ""
                return detail.contains(officeServer) || detail.contains(otherServer)
            })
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
        let passed = assertions.filter(\.passed).count
        return ScenarioResult(
            name: name, clientCount: assertions.count, clientsOpened: assertions.count, clientsWithFirstByte: passed,
            clientsClosedEarly: assertions.count - passed, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: assertions, notes: notes
        )
    }
}
