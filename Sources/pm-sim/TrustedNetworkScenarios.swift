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

    /// No VPN, DoH never answers, and the network's own server knows the upstream's name (decision 0058). Untrusted,
    /// the name is refused as decision 0050 refuses it. Trusted by the user's entry, then by a configuration profile's,
    /// it resolves through the network's server and the answered address reaches the upstream. Another network,
    /// with different servers, stays refused.
    @RuntimeActor
    static func proxyNamesViaTrustedNetwork() async throws -> ScenarioResult {
        let name = "dns-proxy-names-via-trusted-network"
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
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: environment)

        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
        let pushed = FakePushedResolverObserver()
        let managed = FakeManagedPreferences()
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
                wake: FakeSystemWakeObserver(),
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
            func joins(_ servers: [String]) {
                pushed.emit(PushedResolverReading(network: NetworkResolver(
                    serviceID: "wifi", interface: "en0", servers: servers, domains: ["corp.example"]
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
            check("untrusted, the network's server is not asked for it", office.count(proxyName) == 0)

            let entry = TrustedNetwork(name: "Office", dnsServers: [officeServer], domains: ["corp.example"])
            try await reload { $0.dnsTrustedNetworks = [entry] }
            check("the user's entry matches the network", try await settles {
                $0.networkTrust.matchedID == entry.id && $0.networkTrust.matchedSource == .user
            })
            let dohBefore = doh.accepted
            let resolved = try await resolve(proxyName)
            check("trusted, the proxy's name resolves through the network's server", resolved == answer && office.count(proxyName) == 1)
            check("DoH is not asked for the proxy's name", doh.accepted == dohBefore)
            check("the answered address reaches the upstream proxy", await reachesTheUpstream(at: resolved ?? "0.0.0.0"))

            joins([otherServer])
            check("on another network the entry no longer matches", try await settles {
                $0.networkTrust.servers == [otherServer] && $0.networkTrust.matchedID == nil
            })
            check("on another network the proxy's name is refused", try await resolve(proxyName) == nil && other.count(proxyName) == 0)

            try await reload { $0.dnsTrustedNetworks = [] }
            managed.set([ManagedTrustedNetworksReader.trustedNetworksKey: [
                ["Name": "Office (managed)", "DNSServers": [officeServer], "Domains": ["corp.example"]],
            ]])
            joins([officeServer])
            check("the profile's entry matches the network", try await settles { $0.networkTrust.matchedSource == .managed })
            check("trusted by the profile, the proxy's name resolves", try await resolve(proxyName) == answer && office.count(proxyName) == 2)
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
            check("the profile is reported with counts", details("config.managed_trusted_networks").last == "count=1 dropped=0 user_entries=allowed")
            check("no event carries a network server's address", !events.contains {
                ($0.detail ?? "").contains(officeServer) || ($0.detail ?? "").contains(otherServer)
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
