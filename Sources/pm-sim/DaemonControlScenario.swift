// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import ConduitRuntime
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import ProxyAuth
import ProxyKernel

/// `daemon-control` (decision 0080): what `pmctl` asks of the daemon, over its socket, with the actual host on a fake Mac whose system DNS
/// and system proxy Conduit manages. A Stop of everything gives the Mac its own settings back and saves nothing, so the next Start brings
/// back what ran.
enum DaemonControlScenario {
    private static let ownServers = NetworkSettingValue.list(["192.0.2.1"])

    @RuntimeActor
    static func run() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        var notes = ["a fake Mac, loopback listeners and a socket in a scratch directory; no machine or helper effects"]
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }

        // A short path: the state directory holds the socket.
        let scratch = URL(fileURLWithPath: "/tmp/pm-dmn-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let home = scratch.appendingPathComponent("home", isDirectory: true)
        let environment = RuntimeEnvironment.isolated(stateDirectory: scratch.appendingPathComponent("s", isDirectory: true))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var session: StateRootSession?
        let releaseFailures = NIOLockedValueBox(0)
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
        config.tunnelDefinitions = [TunnelDefinition(localPort: 0, remoteHost: "127.0.0.1", remotePort: upstream.port)]
        try ProxyConfigPersistence.save(config, in: environment)
        try PlatformConfigPersistence.save(
            PlatformIntegrationConfig(manageSystemProxy: true, manageEnvironmentVariables: true, manageSystemDNS: true), in: environment
        )

        let location = "55555555-5555-5555-5555-555555555555"
        let locations = FakeNetworkLocationStore(snapshot: .init(activeLocationID: location, services: [
            LocationServiceSettings(locationID: location, serviceID: "66666666-6666-6666-6666-666666666666", name: "Wi-Fi",
                                    enabled: true, proxies: [:], dns: ["ServerAddresses": ownServers]),
        ]))
        let machine = FakeMachine(resolverDirectory: scratch.appendingPathComponent("resolver", isDirectory: true))
        let vpn = FakeVPNStatusObserver()
        let gate = CommandGate()
        let host = try await RuntimeHost.open(
            stateSession: session!, logger: DiscardingLogSink(), startupAllowsMissing: false,
            startedAt: Date(timeIntervalSince1970: 1_700_000_000), terminalExit: {},
            effects: RuntimeHostEffects(
                privilege: { _ in RuntimePrivilegeAdapters(client: machine, helperStatus: nil) },
                credentials: InMemorySecretStore(), kerberosTicketRecovery: FakeKerberosTicketRecovery(), gss: .injected { NoGSS() },
                pacEvaluator: FakePacEvaluator(), connectivityProbe: .injected(SimulatedUpstreams.unreachable),
                portHolderProbe: FakeListenerPortHolderProbe(), loopbackPortProbe: FakeLoopbackPortProbe().liveness(port:),
                commandRunner: { gate.pass(); return try machine.run($0, $1) }, dnsProbe: FakeDNSProbe().liveness(onPort:), relayRecheckPause: { _ in },
                networkPath: FakeNetworkPathObserver(), networkLocation: FakeNetworkLocationObserver(),
                networkLocationStoreFactory: { _ in locations }, vpnStatusMonitor: { _, _ in vpn },
                pushedResolvers: FakePushedResolverObserver(), managedPreferences: FakeManagedPreferences(),
                trustProbe: FakeTrustedNetworkProbe(), ciscoProfiles: FakeCiscoProfileDirectory(), wake: FakeSystemWakeObserver(),
                homeDirectory: home, resolverDirectory: machine.resolverDirectory.path, stateFiles: StateFileAccess.operatingSystem()
            )
        )
        func waitUntil(_ condition: () async throws -> Bool) async throws -> Bool {
            for _ in 0..<1_000 {
                if try await condition() { return true }
                try await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
        func savedDNS() -> Bool? { (try? ProxyConfigPersistence.load(in: environment, allowMissing: false))?.dnsForwarderEnabled }
        func files() throws -> [Data] { [try Data(contentsOf: environment.configFile), try Data(contentsOf: environment.platformConfigFile)] }
        func ownDNS() -> Bool { (try? locations.snapshot().services[0].dns["ServerAddresses"]) == ownServers && !machine.dnsRelayRunning }
        func conduitDNS() -> Bool { machine.dnsRelayRunning && (try? locations.snapshot().services[0].dns["ServerAddresses"]) == .list(["127.0.0.1"]) }

        let path = ControlSocket.path(in: environment.configDirectory)
        let profile = try RuntimeServiceProfile.inProcessApp()
        let socket = try RuntimeControlSocket(host: host, path: path, profile: profile, retryInterval: .milliseconds(20))
        do {
            // Something else holds the socket's place, so the daemon cannot be controlled yet. It must serve all the same.
            try Data("not a socket".utf8).write(to: URL(fileURLWithPath: path))
            try await host.startAtLaunch(opening: socket)
            try await Task.sleep(for: .milliseconds(200))
            check("a blocked socket does not keep the daemon from serving", conduitDNS() && host.status().dnsRunState == "running")
            check("and the file in its place is left alone", try Data(contentsOf: URL(fileURLWithPath: path)) == Data("not a socket".utf8))
            _ = await host.flushEvents()
            let log = try String(contentsOf: environment.eventsFile, encoding: .utf8)
            check("the cause is recorded once, however often it is tried",
                  log.components(separatedBy: "control.socket_unavailable").count == 2 && log.contains("reason=occupied"))
            try FileManager.default.removeItem(atPath: path)

            let client = try makeFramedRuntimeClient(
                transport: ControlSocketTransport(path: path), limits: profile.clientFrameLimits, wireBudgetCap: profile.wireBudgetCap
            )
            func status() async throws -> ControlRuntimeSnapshot { try await client.readSnapshot(deadline: soon) }
            var opened = false
            for _ in 0..<200 where !opened {
                opened = (try? await status()) != nil
                if !opened { try await Task.sleep(for: .milliseconds(20)) }
            }
            check("the socket opens once its place is free", opened)

            func submit(_ command: ControlRuntimeCommand) async throws -> ControlAdmission {
                // One Stop of everything is admitted at a time. A busy host admitted nothing, so `pmctl` asks again, as here.
                while true {
                    do {
                        return try await client.submit(
                            command, requestID: ControlRequestID(rawValue: UUID()), expectedIncarnation: host.incarnation, deadline: soon
                        )
                    } catch RuntimeClientError.wire(.busy) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                }
            }
            func settle(_ admission: ControlAdmission) async throws -> ControlOperationOutcome? {
                let operation: ControlOperationID
                switch admission {
                case .accepted(let id), .joined(let id): operation = id
                case .rejected: return nil
                }
                let deadline = soon
                while ContinuousClock.now < deadline.instant {
                    if case .finished(let outcome) = try await client.outcome(
                        of: operation, expectedIncarnation: host.incarnation, deadline: deadline
                    ) { return outcome }
                    try await Task.sleep(for: .milliseconds(5))
                }
                return nil
            }
            func start() async throws -> [ControlModuleReceipt]? {
                let now = try await status().stamp.lifecycleRevision
                guard case .configurationSettled(let receipt)? = try await settle(try await submit(.startRuntime(ifLifecycleRevision: now)))
                else { return nil }
                return receipt.modules
            }
            func stopped(_ outcome: ControlOperationOutcome?) -> Bool {
                guard case .completed(let completion)? = outcome else { return false }
                return completion.command == .stopRuntime && completion.result == .settled
            }
            func allDown() async throws -> Bool {
                let now = try await status()
                return now.proxyState == .stopped && now.dnsRunState == .stopped && now.tunnelsRunState == .stopped
            }
            let everything = ControlModule.allCases.map { ControlModuleReceipt(module: $0, result: .started) }

            let before = try files()
            let beforeStop = try await status().stamp.lifecycleRevision
            check("a Stop of everything completes", stopped(try await settle(try await submit(.stopRuntime))))
            check("and everything is down", try await allDown())
            check("the Mac has its own DNS servers and no proxy again", ownDNS() && !machine.service("Wi-Fi").routesThroughAProxy)
            check("no settings file changed, and DNS is still saved as on", try files() == before && savedDNS() == true)

            check("a Start from before that Stop is refused",
                  try await submit(.startRuntime(ifLifecycleRevision: beforeStop)) == .rejected(.staleRevision))
            check("and starts nothing", try await allDown() && ownDNS())
            check("a Start names every module it started", try await start() == everything)
            check("DNS is back without anyone turning it on", conduitDNS() && savedDNS() == true)
            check("a second Start changes nothing", try await start() == everything && conduitDNS())

            // A Stop sent while a Start still runs wins, whichever part of the Start it meets.
            for _ in 0..<5 {
                _ = try await settle(try await submit(.stopRuntime))
                let now = try await status().stamp.lifecycleRevision
                let starting = try await submit(.startRuntime(ifLifecycleRevision: now))
                let stopping = try await submit(.stopRuntime)
                _ = try await settle(starting)
                let down = stopped(try await settle(stopping))
                guard try await allDown(), down, ownDNS() else {
                    check("a Stop overtakes a Start", false)
                    break
                }
            }
            check("after five overtaken Starts everything is down and DNS is saved as on", try await allDown() && savedDNS() == true)

            // The daemon's own start is no different: a Stop during it wins, and does not end the daemon.
            async let launch: Void = host.startAtLaunch(opening: nil)
            await Task.yield()
            let early = stopped(try await settle(try await submit(.stopRuntime)))
            try await launch
            let stayedDown = try await allDown()
            check("a Stop during the daemon's own start wins and is no failure", early && stayedDown && ownDNS())

            // A reload ends that start by replacing the settings it read. Nobody else would start the runtime then. The start is held at
            // its first command to the Mac, after it read them.
            gate.arm()
            async let relaunch: Void = host.startAtLaunch(opening: nil)
            let reached = try await waitUntil { gate.reached }
            var changed = try ProxyConfigPersistence.load(in: environment, allowMissing: false)
            changed.profileName = "Reloaded"
            try ProxyConfigPersistence.save(changed, in: environment)
            let reload = try await submit(.reload)
            let adopted = try await waitUntil { try await status().profileName == "Reloaded" }
            gate.release()
            _ = try await settle(reload)
            try await relaunch
            await host.flushEvents()
            let replaced = try String(contentsOf: environment.eventsFile, encoding: .utf8).contains("input_replaced")
            let running = try await status()
            check("a reload during the daemon's own start replaces what it read", reached && adopted && replaced)
            check("and the runtime starts all the same, with the new settings",
                  running.proxyState != .stopped && running.dnsRunState == .running && running.profileName == "Reloaded" && conduitDNS())

            // Two people stop at once.
            _ = try await start()
            async let one = submit(.stopRuntime)
            async let two = submit(.stopRuntime)
            let both = [try await one, try await two]
            var ended = 0
            for admission in both { if stopped(try await settle(admission)) { ended += 1 } }
            check("two Stops at once both end with everything down", try await allDown() && ended >= 1)

            // A Stop that cannot give the Mac its servers back must say so, and must not leave it pointing at nothing.
            _ = try await start()
            locations.refuseWrites(true)
            check("a Stop that cannot restore system DNS fails",
                  try await settle(try await submit(.stopRuntime)) == .failed(.cleanupIncomplete))
            check("and DNS goes on answering", try await status().dnsRunState == .running && conduitDNS())
            locations.refuseWrites(false)
            check("the next Stop finishes it", stopped(try await settle(try await submit(.stopRuntime))) && ownDNS())
            check("and DNS is still saved as on", savedDNS() == true)

            // Turning DNS off is a different command. It is a setting, and a Start of everything keeps to it.
            _ = try await start()
            _ = try await settle(try await submit(.stop(.dns)))
            check("turning DNS off saves it", savedDNS() == false)
            _ = try await settle(try await submit(.stopRuntime))
            check("a Start of everything then leaves DNS off",
                  try await start()?.first { $0.module == .dns }?.result == .notConfigured && ownDNS() && savedDNS() == false)

            // A Quit would leave a daemon that can never start again.
            let quit = ControlRuntimeCommand.quit(total: try ControlWireBudget(1_000), flush: .none)
            check("a Quit over the socket is refused", try await submit(quit) == .rejected(.notImplemented))
            let restarted = try await start()
            check("and the daemon goes on", try await status().proxyState == .running && restarted != nil)
        } catch {
            notes.append("failed: \(error)")
            check("the scenario ran to its end", false)
        }

        await host.shutdown()
        check("the socket answers until the host is down", FileManager.default.fileExists(atPath: path))
        await socket.close()
        check("and is then gone", !FileManager.default.fileExists(atPath: path))
        let settled = await host.settleStoppedEffects(until: ContinuousClock.now.advanced(by: .seconds(5)))
        let flush = await host.flushEvents()
        check("the host settles and flushes", settled == .settled && flush.allConfirmed)
        check("its last event is the socket's end",
              ((try? String(contentsOf: environment.eventsFile, encoding: .utf8)) ?? "").contains("control.socket_closed"))
        session = nil
        if settled == .settled, flush.allConfirmed, releaseFailures.withLockedValue({ $0 }) == 0 {
            do { try FileManager.default.removeItem(at: scratch) } catch { notes.append("scratch kept at \(scratch.path): \(error)") }
        } else {
            notes.append("shutdown not confirmed: scratch kept at \(scratch.path)")
        }
        return ScenarioResult(
            name: "daemon-control", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(began), aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil, assertions: assertions, notes: notes
        )
    }

    private static var soon: RuntimeDeadline { .after(.seconds(10), from: ContinuousClock.now) }
}

/// Holds the host's next command to the Mac until it is released.
private final class CommandGate: Sendable {
    private let state = NIOLockedValueBox<(armed: Bool, reached: Bool)>((false, false))
    private let opened = DispatchSemaphore(value: 0)

    var reached: Bool { state.withLockedValue { $0.reached } }

    func arm() { state.withLockedValue { $0 = (true, false) } }

    func pass() {
        let holds = state.withLockedValue { state in
            defer { if state.armed { state = (false, true) } }
            return state.armed
        }
        // A failure bound: the scenario releases it long before.
        if holds { _ = opened.wait(timeout: .now() + 10) }
    }

    func release() { opened.signal() }
}
