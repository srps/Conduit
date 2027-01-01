// SPDX-License-Identifier: Apache-2.0
import ConduitRuntime
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import ProxyAuth
import ProxyKernel

/// A fake Mac and a scratch state directory for the daemon's scenarios. Each `launch` opens a host on them as a daemon process does, and
/// finds what the one before left: the settings, the recorded Stops and the Mac's own network settings.
@RuntimeActor
final class DaemonMac {
    private static let ownServers = NetworkSettingValue.list(["192.0.2.1"])

    let environment: RuntimeEnvironment
    let machine: FakeMachine
    let locations: FakeNetworkLocationStore
    let gate = CommandGate()
    /// What a launch hears from port 53 when it asks whether another resolver runs there.
    var dnsProbe = FakeDNSProbe()
    private let scratch: URL
    private var session: StateRootSession?
    private let releaseFailures = NIOLockedValueBox(0)

    /// Conduit manages the system proxy and system DNS here, and the settings turn on the proxy, DNS and one tunnel.
    init() async throws {
        // A short path: the state directory holds the socket.
        scratch = URL(fileURLWithPath: "/tmp/pm-dmn-\(UUID().uuidString.prefix(8))", isDirectory: true)
        environment = RuntimeEnvironment.isolated(stateDirectory: scratch.appendingPathComponent("s", isDirectory: true))
        machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let location = "55555555-5555-5555-5555-555555555555"
        locations = FakeNetworkLocationStore(snapshot: .init(activeLocationID: location, services: [
            LocationServiceSettings(locationID: location, serviceID: "66666666-6666-6666-6666-666666666666", name: "Wi-Fi",
                                    enabled: true, proxies: [:], dns: ["ServerAddresses": Self.ownServers]),
        ]))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        switch StateRootBootstrap.acquire(
            environment, createRootIfMissing: true, fileSystem: OSStateRootFileSystem(), leasing: OSStateWriterLeasing(),
            onReleaseFailure: { [releaseFailures] _ in releaseFailures.withLockedValue { $0 += 1 } }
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
        config.tunnelDefinitions = [TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: upstream.port)]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(
            PlatformIntegrationConfig(manageSystemProxy: true, manageEnvironmentVariables: true, manageSystemDNS: true), in: environment
        )
    }

    private var home: URL { scratch.appendingPathComponent("home", isDirectory: true) }

    var hasOwnDNS: Bool { dnsServers == Self.ownServers && machine.dnsEntryStore.ownKey == nil && !machine.dnsRelayRunning }
    var hasConduitDNS: Bool { machine.dnsEntryStore.ownKey != nil && machine.dnsRelayRunning }
    private var dnsServers: NetworkSettingValue? { (try? locations.snapshot())?.services[0].dns["ServerAddresses"] }

    func launch() async throws -> RuntimeHost {
        guard let session else { throw ScenarioExecutionError(message: "this Mac's scenario has ended") }
        let machine = machine, locations = locations, gate = gate, dnsProbe = dnsProbe, vpn = FakeVPNStatusObserver()
        return try await RuntimeHost.open(
            stateSession: session, logger: DiscardingLogSink(), startupAllowsMissing: false,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), terminalExit: {},
            effects: RuntimeHostEffects(
                privilege: { _ in RuntimePrivilegeAdapters(client: machine, helperStatus: nil) },
                credentials: InMemorySecretStore(), kerberosTicketRecovery: FakeKerberosTicketRecovery(), gss: .injected { NoGSS() },
                pacEvaluator: FakePacEvaluator(), connectivityProbe: .injected(SimulatedUpstreams.unreachable),
                portHolderProbe: FakeListenerPortHolderProbe(), loopbackPortProbe: FakeLoopbackPortProbe().liveness(port:),
                commandRunner: { gate.pass(); return try machine.run($0, $1) }, dnsProbe: dnsProbe.liveness(onPort:), relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(), networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in locations }, vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: FakePushedResolverObserver(), managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(), systemNames: NoSystemNameRules(), ciscoProfiles: FakeCiscoProfileDirectory(), wake: FakeSystemWakeObserver(),
                homeDirectory: home, resolverDirectory: machine.resolverDirectory.path, stateFiles: StateFileAccess.operatingSystem()
            )
        )
    }

    /// Leaves the Mac as a version before 0082 did while DNS ran: 127.0.0.1 in the network settings, the servers it replaced in the journal.
    func replaceDNSAsBefore0082() throws {
        try LocationSettingsRecovery(store: locations, journal: PlatformStateJournal(fileURL: environment.platformStateFile), emit: { _ in })
            .apply(kind: .dns, desired: ["ServerAddresses": .list(["127.0.0.1"])], config: ProxyConfig())
    }

    /// Changes the settings file, as a person's editor does.
    func edit(_ change: (inout ProxyConfig) -> Void) throws {
        var config = try ProxyConfigPersistence.load(in: environment, allowMissing: false)
        change(&config)
        try ProxyConfigPersistence.save(config, in: environment)
    }

    /// Releases the state directory and removes it. It is kept for a look when a host did not confirm its end.
    func end(confirmed: Bool, notes: inout [String]) {
        session = nil
        guard confirmed, releaseFailures.withLockedValue({ $0 }) == 0 else {
            notes.append("shutdown not confirmed: scratch kept at \(scratch.path)")
            return
        }
        do { try FileManager.default.removeItem(at: scratch) } catch { notes.append("scratch kept at \(scratch.path): \(error)") }
    }
}

@RuntimeActor
func waitUntil(_ condition: @RuntimeActor () async throws -> Bool) async throws -> Bool {
    for _ in 0..<1_000 {
        if try await condition() { return true }
        try await Task.sleep(for: .milliseconds(5))
    }
    return false
}

/// Counts the host's commands to the Mac, and can hold one of them until it is released.
final class CommandGate: Sendable {
    private struct State {
        var count = 0
        /// The number of the command to hold.
        var held: Int?
        var reached = false
    }

    private let state = NIOLockedValueBox(State())
    private let opened = DispatchSemaphore(value: 0)

    var reached: Bool { state.withLockedValue { $0.reached } }
    var count: Int { state.withLockedValue { $0.count } }

    /// Holds the command that comes after `skipping` more.
    func arm(skipping: Int = 0) {
        state.withLockedValue { state in
            state.held = state.count + skipping + 1
            state.reached = false
        }
    }

    func pass() {
        let holds = state.withLockedValue { state in
            state.count += 1
            guard state.held == state.count else { return false }
            state.held = nil
            state.reached = true
            return true
        }
        // A failure bound: the scenario releases it long before.
        if holds { _ = opened.wait(timeout: .now() + 10) }
    }

    /// Lets the held command go on, or holds none if it never came.
    func release() {
        let waits = state.withLockedValue { state in
            defer { state.held = nil }
            return state.held == nil && state.reached
        }
        if waits { opened.signal() }
    }
}
