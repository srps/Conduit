// SPDX-License-Identifier: Apache-2.0
import NIOPosix
import XCTest
import ConduitShared
@testable import ConduitControl
@testable import ConduitRuntime
@testable import PlatformMac
@testable import ProxyKernel

/// Once armed, holds the next DNS start between its UDP and TCP binds, so a DNS edit's restart stays mid-rebind until it opens.
private actor RebindGate {
    private var armed = false
    private(set) var holding = false
    private var release: CheckedContinuation<Void, Never>?

    func arm() { armed = true }

    func hold() async {
        guard armed else { return }
        armed = false
        holding = true
        await withCheckedContinuation { release = $0 }
    }

    func open() {
        armed = false
        release?.resume()
        release = nil
    }
}

/// How the host keeps the Mac's DNS on Conduit through the helper's entry (decision 0082), over a `FakeMachine` whose helper runs the real
/// publisher. A store change reaches the helper through `syncDNSEntry()`, and the host through the observers' fakes.
final class RuntimeHostDNSEntryTests: XCTestCase {
    private var harness: InteractiveHostHarness?
    private let vpn = "com.cisco.anyconnect"
    private let tunnelServer = "192.0.2.53"
    private let corpIP = "198.51.100.10"

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    private struct Running {
        let host: RuntimeHost
        let harness: InteractiveHostHarness
        let locations: FakeNetworkLocationStore

        var machine: FakeMachine { harness.machine }

        @RuntimeActor var lines: [String] {
            host.orchestrator.eventLog.events.map { "\($0.event) \($0.detail ?? "")" }
        }

        @RuntimeActor var entryLines: [String] { lines.filter { $0.hasPrefix("dns.entry_") } }

        @RuntimeActor func index(_ prefix: String) -> Int? {
            lines.firstIndex { $0.hasPrefix(prefix) }
        }

        @RuntimeActor func report(_ state: VPNObservedState, live: [String]) async {
            harness.vpn.liveInterfaceNames = live
            harness.vpn.connectedInterfaceName = live.first
            harness.vpn.emit(state)
            await host.deliveries.drain()
        }

        func dns(_ index: Int) throws -> NetworkSettingValue? { try locations.snapshot().services[index].dns["ServerAddresses"] }

        /// A failure bound on real effects: polls an observed boundary, never decides by time.
        @RuntimeActor func eventually(_ condition: @RuntimeActor () -> Bool) async throws -> Bool {
            for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
            return condition()
        }
    }

    private var tunnel: DNSEntryTunnel { DNSEntryTunnel(service: vpn, servers: [tunnelServer])! }

    private func fullTunnel() -> PushedResolver {
        PushedResolver(
            serviceID: vpn, searchOrder: 1, interface: "utun6", domains: ["corp.example"], servers: [tunnelServer], overridesPrimary: true
        )
    }

    /// A running host with **Manage system DNS** on. `vpn` puts a full tunnel in the store and in what Conduit reads of it; its interface
    /// comes up with `report`. `replaced` is an install from before decision 0082, `prepare` runs before the host opens.
    @RuntimeActor private func start(
        vpn: Bool = false, replaced: Bool = false, manages: Bool = true, dnsOnly: Bool = false, idle: Bool = false,
        rebind: RebindGate? = nil,
        prepare: (InteractiveHostHarness, FakeNetworkLocationStore) throws -> Void = { _, _ in }
    ) async throws -> Running {
        let corp = try await FakeSplitDNSServer.start(domain: "corp.example", ip: corpIP)
        let doh = try await AnsweringDoHProvider.start(group: MultiThreadedEventLoopGroup.singleton, ip: "203.0.113.7")
        addTeardownBlock {
            await corp.stop()
            await doh.channel.closeForTest()
        }
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [UpstreamProxy(name: "Synthetic", host: "127.0.0.1", port: 9, priority: 0)]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        let harness = try InteractiveHostHarness(config: config, platform: PlatformIntegrationConfig(manageSystemDNS: manages))
        self.harness = harness
        harness.dnsForwarderTuning = SplitDNSProbe.tuning([tunnelServer: corp.port])
        if vpn {
            harness.pushedResolvers.primedReading = PushedResolverReading(resolvers: [fullTunnel()])
            harness.machine.dnsEntryStore.connectFullTunnel(self.vpn, servers: [tunnelServer])
        }
        let locations = NetworkLocationFixture.store()
        harness.locationStore = locations
        if replaced { try NetworkLocationFixture.replaceDNSAsBefore0082(in: locations, environment: harness.environment) }
        try prepare(harness, locations)
        let host = try await harness.makeHost()
        if let rebind {
            // These tests send no lookups, so the forwarder needs no split-DNS or trust wiring.
            host.orchestrator.dnsForwarder = LocalDNSForwarder(
                group: MultiThreadedEventLoopGroup.singleton, logger: DiscardingLogSink(),
                configProvider: host.orchestrator.configSnapshotProvider,
                willBindTCP: { _ in await rebind.hold() }
            )
            addTeardownBlock { await rebind.open() }
        }
        if idle { return Running(host: host, harness: harness, locations: locations) }
        if dnsOnly {
            _ = try await host.startDNS()
        } else {
            try await host.startRuntime()
        }
        await host.deliveries.drain()
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        return Running(host: host, harness: harness, locations: locations)
    }

    /// Saves an edit of the configuration, as a person's editor does, and returns the reload that adopts it.
    @RuntimeActor private func reload(_ running: Running, _ edit: (inout ProxyConfig) -> Void) throws -> Task<Void, Never> {
        var edited = try ProxyConfigPersistence.load(in: running.harness.environment, allowMissing: false)
        edit(&edited)
        try ProxyConfigPersistence.save(edited, in: running.harness.environment)
        let host = running.host
        return Task { @RuntimeActor in _ = await host.reloadConfiguration() }
    }

    // MARK: - Without a full tunnel

    @RuntimeActor func testADNSStartPublishesTheEntryAndWritesNoNetworkSettings() async throws {
        let running = try await start()
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertEqual(running.machine.dnsRelay.target, running.host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertEqual(running.machine.fakeRelay?.servers, [], "no lookup can reach another server")
        XCTAssertEqual(running.entryLines, ["dns.entry_published service=none"])
        XCTAssertNil(running.host.snapshot()?.dnsError)
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
        XCTAssertEqual(try running.dns(1), .list(["192.0.2.2"]))
        XCTAssertFalse(PlatformStateJournal(fileURL: running.harness.environment.platformStateFile).hasRecords(for: .systemDNS))
    }

    @RuntimeActor func testNothingIsAskedWhileSystemDNSIsNotManaged() async throws {
        let running = try await start(manages: false)
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests, [])
        XCTAssertNil(running.host.dnsEntryCheck)
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests, [])
    }

    /// launchd restarts a helper that crashed, and it comes back with nothing. Conduit sees its entry leave the store, and asks again.
    @RuntimeActor func testAHelperThatDiedIsAskedAgainAtOnce() async throws {
        let running = try await start()
        running.machine.killHelper()
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, "configd took the entry with the helper")
        running.machine.startHelper()
        running.harness.pushedResolvers.reportEntry(false)
        await running.host.deliveries.drain()
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertEqual(running.machine.dnsRelay.target, running.host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests.count, 2)
    }

    /// A failed ask shows an error, and the check asks again by itself until one lands.
    @RuntimeActor func testAFailedAskIsTheDNSErrorUntilTheCheckLandsOne() async throws {
        let running = try await start { harness, _ in
            harness.machine.privilege.failsDNSEntry = true
            harness.dnsEntryCheckInterval = .milliseconds(150)
        }
        XCTAssertNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertEqual(running.host.snapshot()?.dnsError, "System DNS not applied. The Mac uses the network's DNS. Conduit still checks its proxies' addresses itself.")
        let retried = try await running.eventually { running.machine.privilege.dnsEntryRequests.count > 3 }
        XCTAssertTrue(retried)
        XCTAssertEqual(running.entryLines.count, 1, "one failure is told once: \(running.entryLines)")
        running.machine.privilege.failsDNSEntry = false
        let landed = try await running.eventually { running.host.snapshot()?.dnsError == nil }
        XCTAssertTrue(landed)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertEqual(running.entryLines.last, "dns.entry_published service=none")
    }

    /// A gap is told once it has lasted, once, and again only after the entry was back. Conduit's own lookup stays on through it.
    @RuntimeActor func testAMissingEntryIsToldOnceUntilItWasBack() async throws {
        let running = try await start { harness, _ in
            harness.machine.privilege.failsDNSEntry = true
            harness.dnsEntryCheckInterval = .milliseconds(150)
            harness.dnsEntryGapNotice = .milliseconds(300)
        }
        func told() -> Int { running.lines.filter { $0.hasPrefix("dns.entry_missing") }.count }
        XCTAssertEqual(told(), 0, "a gap is not told before it has lasted")
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
        let first = try await running.eventually { told() == 1 }
        XCTAssertTrue(first)
        let asked = running.machine.privilege.dnsEntryRequests.count
        let askedOn = try await running.eventually { running.machine.privilege.dnsEntryRequests.count > asked + 3 }
        XCTAssertTrue(askedOn)
        XCTAssertEqual(told(), 1, "the same gap is not told again")

        running.machine.privilege.failsDNSEntry = false
        let back = try await running.eventually { running.host.snapshot()?.dnsError == nil }
        XCTAssertTrue(back)
        running.machine.fakeRelay?.verdict = .refused
        running.machine.tickHelper()
        running.machine.tickHelper()
        running.harness.pushedResolvers.reportEntry(false)
        let second = try await running.eventually { told() == 2 }
        XCTAssertTrue(second, "a new gap is told")
    }

    /// The helper puts the entry back by itself, and every ask of the host still fails. A later gap is a new one.
    @RuntimeActor func testAnEntryTheHelperPutBackByItselfEndsTheGap() async throws {
        let running = try await start { harness, _ in
            harness.machine.privilege.failsDNSEntry = true
            harness.dnsEntryGapNotice = .milliseconds(200)
        }
        func told() -> Int { running.lines.filter { $0.hasPrefix("dns.entry_missing") }.count }
        let first = try await running.eventually { told() == 1 }
        XCTAssertTrue(first)
        running.harness.pushedResolvers.reportEntry(true)
        await running.host.deliveries.drain()
        running.harness.pushedResolvers.reportEntry(false)
        let second = try await running.eventually { told() == 2 }
        XCTAssertTrue(second, "a new gap is told")
    }

    /// Another program holds the entry all along. A failed ask in between makes it no new gap.
    @RuntimeActor func testAnotherProgramsEntryIsToldOnceAcrossAFailedAsk() async throws {
        let running = try await start { harness, _ in
            harness.machine.dnsEntryStore.placeForeignKey(["ServerAddresses": .strings(["127.0.0.1"])])
            harness.dnsEntryGapNotice = .milliseconds(300)
        }
        running.harness.pushedResolvers.reportEntry(true)
        await running.host.deliveries.drain()
        func told() -> Int { running.lines.filter { $0.hasPrefix("dns.entry_missing") }.count }
        let first = try await running.eventually { told() == 1 }
        XCTAssertTrue(first, "\(running.entryLines) \(running.host.dnsEntry.state)")
        for fails in [true, false] {
            running.machine.privilege.failsDNSEntry = fails
            running.host.requestDNSEntry(refresh: true)
            await running.host.deliveries.drain()
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(told(), 1)
    }

    // MARK: - A start (decision 0086)

    /// A host not started yet, with a PAC file whose fetch is held, which holds the proxy's start before its listener binds.
    @RuntimeActor private func idleWithHeldPAC(
        manages: Bool = true, rebind: RebindGate? = nil, _ edit: @escaping (inout ProxyConfig) -> Void = { _ in }
    ) async throws -> (Running, HeldPACFetch) {
        let pac = HeldPACFetch()
        let running = try await start(manages: manages, idle: true, rebind: rebind) { harness, _ in
            harness.pacEvaluator = pac
            var config = try ProxyConfigPersistence.load(in: harness.environment, allowMissing: false)
            config.pacRoutingEnabled = true
            config.pacURL = "http://pac.corp.example/proxy.pac"
            edit(&config)
            try ProxyConfigPersistence.save(config, in: harness.environment)
        }
        XCTAssertFalse(pac.isHeld, "a proxy that is down fetches nothing")
        return (running, pac)
    }

    @RuntimeActor private func waitUntilFetching(_ pac: HeldPACFetch, _ running: Running) async throws {
        let held = try await running.eventually { pac.isHeld }
        XCTAssertTrue(held, "the proxy's start fetches the PAC file: \(running.lines)")
    }

    @RuntimeActor private func assertDNSRunsBeforeTheProxy(_ running: Running, line: UInt = #line) {
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running, line: line)
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive, "the PAC host is not macOS's to find", line: line)
        XCTAssertNil(running.host.status().bindings.proxyPort, line: line)
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, "the Mac's DNS waits for the proxy", line: line)
    }

    @RuntimeActor private func assertAllDown(_ running: Running, line: UInt = #line) {
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .stopped, line: line)
        XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive, line: line)
        XCTAssertNil(running.host.status().bindings.proxyPort, line: line)
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, line: line)
        XCTAssertTrue(running.host.lanes.dns.isIdle && running.host.lanes.proxy.isIdle, "no lane stays taken", line: line)
        XCTAssertFalse(running.harness.pushedResolvers.isObserving, line: line)
        XCTAssertFalse(running.harness.vpn.isObserving, line: line)
    }

    @RuntimeActor func testAStartRunsDNSBeforeTheProxyAndTheEntryAfterIt() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        let start = Task { try await running.host.startRuntime() }
        try await waitUntilFetching(pac, running)
        assertDNSRunsBeforeTheProxy(running)
        pac.release()
        try await start.value
        XCTAssertNotNil(running.host.status().bindings.proxyPort)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
    }

    /// The app's proxy Start, whose DNS is the companion of decision 0036.
    @RuntimeActor func testAProxyStartRunsItsDNSCompanionFirst() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        let start = Task { try await running.host.startProxy(conditionalDNS: true) }
        try await waitUntilFetching(pac, running)
        assertDNSRunsBeforeTheProxy(running)
        pac.release()
        let outcome = try await start.value
        XCTAssertEqual(outcome.conditionalDNS, .started)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
    }

    /// The servers of a VPN come with the first reading of the network, so the PAC host's name already goes to them.
    @RuntimeActor func testTheProxyStartsWithTheVPNsServersInUse() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        running.harness.pushedResolvers.primedReading = PushedResolverReading(resolvers: [fullTunnel()])
        running.harness.vpn.liveInterfaceNames = ["utun6"]
        running.harness.vpn.connectedInterfaceName = "utun6"
        running.harness.vpn.primedState = .connected
        let start = Task { try await running.host.startRuntime() }
        try await waitUntilFetching(pac, running)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), [tunnelServer])
        pac.release()
        try await start.value
    }

    /// Conduit's port is taken: the proxies' names go to macOS, as without **Manage system DNS**, so the proxies are not lost with it.
    @RuntimeActor func testDNSThatCannotStartLeavesTheProxiesNamesToMacOS() async throws {
        let occupied = try HeldUDPPort()
        for companion in [false, true] {
            let (running, pac) = try await idleWithHeldPAC { $0.dnsForwarderPort = occupied.port }
            pac.release()
            if companion {
                let outcome = try await running.host.startProxy(conditionalDNS: true)
                XCTAssertEqual(outcome.conditionalDNS, .failed)
            } else {
                try await running.host.startRuntime()
            }
            XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .failed)
            XCTAssertNotNil(running.host.snapshot()?.dnsError, "the DNS error is shown")
            XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive)
            XCTAssertNotNil(running.host.status().bindings.proxyPort, "the proxy runs")
            XCTAssertNil(running.machine.dnsEntryStore.ownKey, "the Mac keeps the network's DNS")
            await harness?.tearDown()
            harness = nil
        }
    }

    @RuntimeActor func testAProxyThatCannotBindTakesItsDNSDownToo() async throws {
        let occupied = try HeldTCPListener()
        for companion in [false, true] {
            let (running, pac) = try await idleWithHeldPAC { $0.localPort = occupied.port }
            pac.release()
            do {
                if companion { _ = try await running.host.startProxy(conditionalDNS: true) } else { try await running.host.startRuntime() }
                XCTFail("the proxy cannot bind its port")
            } catch {}
            assertAllDown(running)
            await harness?.tearDown()
            harness = nil
        }
    }

    @RuntimeActor func testAStopBetweenDNSAndTheProxyLeavesNothingUp() async throws {
        for companion in [false, true] {
            for wholeStop in [false, true] {
                let (running, pac) = try await idleWithHeldPAC()
                let start = Task { () -> Void in
                    if companion { _ = try await running.host.startProxy(conditionalDNS: true) } else { try await running.host.startRuntime() }
                }
                try await waitUntilFetching(pac, running)
                let stop = Task { () -> Void in
                    if wholeStop { await running.host.stopRuntime() } else { _ = await running.host.stopProxy() }
                }
                try await Task.sleep(for: .milliseconds(50))
                pac.release()
                await stop.value
                _ = try? await start.value // Superseded by the Stop.
                assertAllDown(running)
                await harness?.tearDown()
                harness = nil
            }
        }
    }

    /// A DNS Stop saves its disable, which replaces what the Start runs from, so it holds the proxy as well (decision 0037).
    @RuntimeActor func testADNSStopBetweenDNSAndTheProxyLeavesNothingUp() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        let start = Task { try await running.host.startProxy(conditionalDNS: true) }
        try await waitUntilFetching(pac, running)
        _ = await running.host.stopDNS()
        XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive)
        pac.release()
        _ = try? await start.value
        assertAllDown(running)
    }

    @RuntimeActor func testAProxyStartBesideADNSStartInFlightWaitsForItsDNS() async throws {
        let gate = RebindGate()
        let (running, pac) = try await idleWithHeldPAC(rebind: gate)
        await gate.arm()
        let dns = Task { try await running.host.startDNS() }
        for _ in 0..<1_000 where !(await gate.holding) { try await Task.sleep(for: .milliseconds(5)) }
        let proxy = Task { try await running.host.startProxy(conditionalDNS: false) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(pac.isHeld, "nothing is fetched while that DNS starts")
        await gate.open()
        try await waitUntilFetching(pac, running)
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
        pac.release()
        _ = try await dns.value
        _ = try await proxy.value
    }

    /// The same for a request that starts DNS together with tunnels.
    @RuntimeActor func testAProxyStartBesideAStartOfDNSAndTunnelsWaitsForItsDNS() async throws {
        let gate = RebindGate()
        let (running, pac) = try await idleWithHeldPAC(rebind: gate)
        await gate.arm()
        let both = Task {
            try await running.host.runStart(
                PrivateModuleSlots(proxy: .none, dns: .start, tunnels: .start),
                expecting: PrivateModuleSlots(proxy: nil, dns: nil, tunnels: nil), operation: .runtimeStart, restartsProxy: false
            )
        }
        for _ in 0..<1_000 where !(await gate.holding) { try await Task.sleep(for: .milliseconds(5)) }
        let proxy = Task { try await running.host.startProxy(conditionalDNS: true) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(pac.isHeld, "nothing is fetched while that DNS starts")
        await gate.open()
        try await waitUntilFetching(pac, running)
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
        pac.release()
        _ = try await both.value
        _ = try await proxy.value
    }

    /// A Restart replaces a Start that waits for the network's first reading. That Start takes its DNS down, and the Restart opens its own.
    @RuntimeActor func testARestartDuringAStartOpensItsOwnDNS() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        // A VPN whose state is not reported keeps the Start waiting.
        running.harness.pushedResolvers.primedReading = PushedResolverReading(resolvers: [fullTunnel()])
        let start = Task { try await running.host.startProxy(conditionalDNS: true) }
        let opened = try await running.eventually { running.host.orchestrator.snapshot.dnsRunState == .running }
        XCTAssertTrue(opened)
        XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive, "the first Start still waits")
        let restart = Task { try await running.host.restartProxy() }
        try await waitUntilFetching(pac, running)
        assertDNSRunsBeforeTheProxy(running)
        pac.release()
        _ = try? await start.value // Superseded by the Restart.
        let outcome = try await restart.value
        XCTAssertEqual(outcome.conditionalDNS, .started)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
    }

    /// The daemon starts each part by itself, and its proxy comes after its DNS too.
    @RuntimeActor func testTheDaemonsLaunchRunsDNSBeforeTheProxy() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        let launch = Task { await running.host.keepRunning(opening: nil) }
        try await waitUntilFetching(pac, running)
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
        XCTAssertNil(running.host.status().bindings.proxyPort)
        pac.release()
        await launch.value
        XCTAssertNotNil(running.host.status().bindings.proxyPort)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
    }

    /// An editor's Start carries edited settings. Their PAC file is the Start's own to fetch, after DNS.
    @RuntimeActor func testAStartWithAnEditedPACFileFetchesItAfterDNS() async throws {
        let (running, pac) = try await idleWithHeldPAC()
        let host = running.host
        var config = try ProxyConfigPersistence.load(in: running.harness.environment, allowMissing: false)
        config.pacURL = "http://pac.corp.example/other.pac"
        func admit(_ proxy: RuntimeModuleAction, _ dns: RuntimeModuleAction, _ tunnels: RuntimeModuleAction) throws -> RuntimeAdmittedStart {
            try host.admitModuleStart(
                PrivateModuleSlots(proxy: proxy, dns: dns, tunnels: tunnels),
                expecting: PrivateModuleSlots(proxy: nil, dns: nil, tunnels: nil), operation: .proxyStart, restartsProxy: false
            ).get()
        }
        // A Start of no tunnels, for the baselines an editor would hold.
        let first = try admit(.none, .none, .start)
        _ = try await host.runAdmittedStart(first)
        let saved = try XCTUnwrap(first.facts.commit?.verifiedInput)
        var admitted = try admit(.start, .conditionalActivation, .none)
        admitted.frozen = host.workflow.frozenInput(
            runtime: config, platform: host.platformConfig,
            runtimeBaseline: RuntimeConfigurationWorkflow.privateBaseline(saved.runtimeReceipt),
            platformBaseline: RuntimeConfigurationWorkflow.privateBaseline(saved.platformReceipt)
        )
        let start = Task { [admitted] in try await host.runAdmittedStart(admitted) }
        try await waitUntilFetching(pac, running)
        XCTAssertTrue(running.lines.contains { $0.hasPrefix("config.routing_changed") })
        assertDNSRunsBeforeTheProxy(running)
        pac.release()
        _ = try await start.value
    }

    /// A DNS Start took DNS from a proxy Start that then fails. What the failed Start takes down leaves the newer owner's notice alone.
    @RuntimeActor func testAProxyThatCannotBindLeavesTheNewerDNSStartsMissingEntryNotice() async throws {
        let occupied = try HeldTCPListener()
        let (running, pac) = try await idleWithHeldPAC { $0.localPort = occupied.port }
        running.machine.privilege.failsDNSEntry = true
        let proxy = Task { try await running.host.startProxy(conditionalDNS: true) }
        try await waitUntilFetching(pac, running)
        _ = try await running.host.startDNS()
        XCTAssertNotNil(running.host.dnsEntryGapCheck)
        pac.release()
        do {
            _ = try await proxy.value
            XCTFail("the proxy cannot bind its port")
        } catch {}
        XCTAssertNotNil(running.host.dnsEntryGapCheck, "the notice is still due")
        XCTAssertTrue(running.host.orchestrator.proxyAddresses.isActive)
    }

    @RuntimeActor func testWithoutManageSystemDNSTheProxyStillStartsFirst() async throws {
        let (running, pac) = try await idleWithHeldPAC(manages: false)
        let start = Task { try await running.host.startRuntime() }
        try await waitUntilFetching(pac, running)
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .stopped)
        pac.release()
        try await start.value
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive)
    }

    /// An ask that fails while the entry is still in the store is no gap: macOS still asks Conduit.
    @RuntimeActor func testAnEntrySeenInTheStoreIsNotMissingWhateverTheLastAskSaid() async throws {
        let running = try await start { harness, _ in
            harness.machine.privilege.failsDNSEntry = true
            harness.dnsEntryGapNotice = .milliseconds(400)
        }
        running.harness.pushedResolvers.reportEntry(true)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(running.lines.contains { $0.hasPrefix("dns.entry_missing") })
        running.harness.pushedResolvers.reportEntry(false)
        let told = try await running.eventually { running.lines.contains { $0.hasPrefix("dns.entry_missing") } }
        XCTAssertTrue(told)
    }

    /// A Stop says nothing, and hands the proxies' names back to macOS.
    @RuntimeActor func testAStopDuringAGapTellsNothing() async throws {
        let running = try await start { harness, _ in
            harness.machine.privilege.failsDNSEntry = true
            harness.dnsEntryGapNotice = .milliseconds(400)
        }
        await running.host.stopRuntime()
        XCTAssertFalse(running.host.orchestrator.proxyAddresses.isActive)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(running.lines.contains { $0.hasPrefix("dns.entry_missing") })
    }

    /// The error reaches a subscriber without a read, at a newer presentation revision.
    @RuntimeActor func testTheDNSErrorReachesASubscriberAndClears() async throws {
        let running = try await start()
        let composition = RuntimeControlComposition(
            host: running.host, limits: try RuntimeServiceFixtures.hostLimits(), timing: .system, scheduling: TaskOwnerScheduling()
        )
        let client = try makeFramedRuntimeClient(
            transport: composition.transport, limits: ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
        )
        let deadline = RuntimeDeadline.after(.seconds(30), from: ContinuousClock.now)
        let stream = try await client.subscribe(.live, deadline: deadline)
        defer { stream.cancel() }
        _ = try await stream.next(deadline)
        let before = try await client.readSnapshot(deadline: deadline)
        XCTAssertNil(before.dnsError)

        running.machine.fakeRelay?.verdict = .refused
        running.machine.tickHelper()
        running.machine.tickHelper()
        running.harness.pushedResolvers.reportEntry(false)
        await running.host.deliveries.drain()
        var pushed: ControlRuntimeSnapshot?
        for _ in 0..<32 where pushed == nil {
            if case .snapshot(let snapshot) = try await stream.next(deadline), snapshot.dnsError != nil { pushed = snapshot }
        }
        XCTAssertEqual(pushed?.dnsError, "System DNS not applied: Conduit's DNS does not answer the helper. The Mac uses the network's DNS. Conduit still checks its proxies' addresses itself.")
        XCTAssertEqual(pushed?.dnsRunState, .running, "the forwarder's own state stays")
        XCTAssertGreaterThan(try XCTUnwrap(pushed).stamp.presentationRevision, before.stamp.presentationRevision)

        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsError = "Forwarder reported its own error" }
        let own = try await client.readSnapshot(deadline: deadline)
        XCTAssertEqual(own.dnsError, "Forwarder reported its own error", "the forwarder's own error wins")
        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsError = nil }

        running.machine.fakeRelay?.verdict = .answered
        running.machine.tickHelper()
        running.harness.pushedResolvers.reportEntry(true)
        await running.host.deliveries.drain()
        let cleared = try await client.readSnapshot(deadline: deadline)
        XCTAssertNil(cleared.dnsError)
    }

    /// The order that asks a domainless entry first is not documented, so a macOS that changes it is told to the user.
    @RuntimeActor func testAnEntryThatIsNotAskedFirstIsAnError() async throws {
        let running = try await start { harness, _ in harness.machine.resolverOrderIgnoresOwnKey = true }
        XCTAssertEqual(running.host.snapshot()?.dnsError, "System DNS not applied: macOS asks another DNS server before Conduit.")
        XCTAssertEqual(running.entryLines, ["dns.entry_published service=none", "dns.entry_not_first service=none"])
    }

    @RuntimeActor func testAMissingHelperIsSaidPlainly() async throws {
        let running = try await start { harness, _ in harness.machine.privilege.dnsEntryReply = .helperMissing }
        XCTAssertEqual(running.host.snapshot()?.dnsError,
                       "System DNS not applied: Manage system DNS needs the helper. Install it in Settings. The Mac uses the network's DNS. Conduit still checks its proxies' addresses itself.")
        XCTAssertEqual(running.entryLines, ["dns.entry_withheld reason=helper_missing"])
    }

    /// A DNS edit rebinds the forwarder. The helper is asked for the new port, and the entry comes back once the new one answers.
    @RuntimeActor func testTheEntryFollowsTheForwarderToANewPort() async throws {
        let running = try await start()
        let first = try XCTUnwrap(running.host.orchestrator.snapshot.bindings.dnsPort)
        await (try reload(running) { $0.dohProviders.append("http://127.0.0.1:9/dns-query") }).value
        await running.host.deliveries.drain()
        let second = try XCTUnwrap(running.host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(running.machine.dnsRelay.target, second)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests.map(\.port), [first, second])
    }

    /// An explicit DNS Start over a running forwarder takes its run over, checks included.
    @RuntimeActor func testADNSStartOverTheRunningForwarderKeepsTheEntryAndItsChecks() async throws {
        let running = try await start { harness, _ in harness.dnsEntryCheckInterval = .milliseconds(20) }
        let outcome = try await running.host.startDNS()
        XCTAssertEqual(outcome.modules.dns, .started)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        let asked = running.machine.privilege.dnsEntryRequests.count
        let checked = try await running.eventually { running.machine.privilege.dnsEntryRequests.count > asked + 2 }
        XCTAssertTrue(checked)
    }

    /// A Start whose proxy cannot bind leaves the running forwarder as it was, and its checks too.
    @RuntimeActor func testAStartWhoseProxyFailsBesideTheRunningForwarderKeepsTheEntryAndItsChecks() async throws {
        let occupied = try HeldTCPListener()
        let running = try await start(dnsOnly: true) { harness, _ in
            var config = try ProxyConfigPersistence.load(in: harness.environment, allowMissing: false)
            config.localPort = occupied.port
            try ProxyConfigPersistence.save(config, in: harness.environment)
            harness.dnsEntryCheckInterval = .milliseconds(20)
        }
        do {
            try await running.host.startRuntime()
            XCTFail("the proxy cannot bind its port")
        } catch {}
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        let asked = running.machine.privilege.dnsEntryRequests.count
        let checked = try await running.eventually { running.machine.privilege.dnsEntryRequests.count > asked + 2 }
        XCTAssertTrue(checked)
    }

    // MARK: - Under a full tunnel

    @RuntimeActor func testTheTunnelIsNamedAfterItsServersAreInUse() async throws {
        let running = try await start(vpn: true)
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, "the VPN's own DNS stays first")
        XCTAssertNil(running.host.snapshot()?.dnsError, "which is no error")

        await running.report(.connected, live: ["utun6"])

        XCTAssertEqual(running.machine.dnsEntryIntent?.tunnel, tunnel)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        let set = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=1"))
        let published = try XCTUnwrap(running.index("dns.entry_published service=com.cisco.anyconnect"))
        XCTAssertLessThan(set, published)
    }

    @RuntimeActor func testADisconnectUnnamesTheTunnelBeforeTheSetDrops() async throws {
        let running = try await start(vpn: true)
        await running.report(.connected, live: ["utun6"])

        running.machine.dnsEntryStore.clientRemove(vpn)
        await running.report(.disconnected(reason: .userInitiated), live: [])

        let unnamed = try XCTUnwrap(running.index("dns.entry_published service=none"))
        let dropped = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=0"))
        XCTAssertLessThan(unnamed, dropped, "the relay forgets the tunnel's servers before the forwarder does")
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey, "and the entry stays")
        XCTAssertEqual(running.machine.fakeRelay?.servers, [])
    }

    /// The helper never heard that the tunnel is not wanted, so its lookups still come here and need the tunnel's servers. A set that comes
    /// back meanwhile replaces the one that waits.
    @RuntimeActor func testAFailedUnnamingKeepsTheTunnelsServersAndTheNewestSetWins() async throws {
        let running = try await start(vpn: true)
        await running.report(.connected, live: ["utun6"])
        running.machine.privilege.failsDNSEntry = true
        await running.report(.disconnected(reason: .userInitiated), live: [])
        XCTAssertEqual(running.host.dnsEntryHeldSet?.rules, [])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.count, 1)

        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.dnsEntryHeldSet?.rules.count, 1)
        running.machine.privilege.failsDNSEntry = false
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertNil(running.host.dnsEntryHeldSet)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.count, 1, "not the empty set from before")
        XCTAssertEqual(running.machine.dnsEntryIntent?.tunnel, tunnel)
    }

    /// A Stop asks for nothing more, and until the helper has answered it the tunnel's lookups still come here.
    @RuntimeActor func testADisconnectDuringAStopWaitsForTheHelpersAnswer() async throws {
        let running = try await start(vpn: true)
        await running.report(.connected, live: ["utun6"])
        running.harness.hold.arm(onQueueLabeled: ".platform-work") { name, _ in name == PrivilegedOperation.stopDNSRelay.rawValue }
        let stop = Task { await running.host.stopRuntime() }
        await running.harness.hold.waitUntilReached()
        running.harness.vpn.liveInterfaceNames = []
        running.harness.vpn.connectedInterfaceName = nil
        running.harness.vpn.emit(.disconnected(reason: .userInitiated))
        let waits = try await running.eventually { running.host.dnsEntryHeldSet != nil }
        XCTAssertTrue(waits)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.count, 1)
        running.harness.hold.release()
        await stop.value
        await running.host.deliveries.drain()
        XCTAssertNil(running.host.dnsEntryHeldSet)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [])
    }

    @RuntimeActor func testASetHeldWhileAnAskIsOutIsDecidedOnAgainBeforeItIsApplied() async throws {
        let running = try await start(vpn: true)
        running.harness.hold.arm(onQueueLabeled: ".platform-work") { name, values in name == "serve-dns" && values.count > 1 }
        running.harness.vpn.liveInterfaceNames = ["utun6"]
        running.harness.vpn.connectedInterfaceName = "utun6"
        running.harness.vpn.emit(.connected)
        await running.harness.hold.waitUntilReached()

        running.machine.dnsEntryStore.clientRemove(vpn)
        running.harness.vpn.liveInterfaceNames = []
        running.harness.vpn.connectedInterfaceName = nil
        running.harness.vpn.emit(.disconnected(reason: .userInitiated))
        let heldSet = try await running.eventually { running.host.dnsEntryHeldSet != nil }
        XCTAssertTrue(heldSet, "the empty set waits for the pass")
        running.harness.hold.release()
        await running.host.deliveries.drain()

        let unnamed = try XCTUnwrap(running.machine.privilege.dnsEntryRequests.last)
        XCTAssertNil(unnamed.tunnel)
        let dropped = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=0"))
        XCTAssertLessThan(try XCTUnwrap(running.lines.lastIndex { $0 == "dns.entry_published service=none" }), dropped)
        XCTAssertNil(running.host.dnsEntryHeldSet)
        XCTAssertNil(running.machine.dnsEntryIntent?.tunnel)
    }

    /// Following turned off while an ask that names the tunnel is out (decision 0059): the empty set waits for the pass, the pass unnames
    /// the tunnel before the forwarder loses its servers, and the observer's reading, which still has the tunnel, names nothing again. Here
    /// the reply lands after the edit's DNS restart has rebound.
    @RuntimeActor func testFollowingTurnedOffWhileAnAskIsOutUnnamesTheTunnelBeforeTheSetDrops() async throws {
        try await assertFollowingTurnedOffWhileAnAskIsOut(replyDuringTheRebind: false)
    }

    /// The same with the reply landing while the rebind is held (#403). There is no port to ask with then, so the set waits for the
    /// restart's end.
    @RuntimeActor func testFollowingTurnedOffWithTheReplyDuringTheRebindUnnamesTheTunnel() async throws {
        try await assertFollowingTurnedOffWhileAnAskIsOut(replyDuringTheRebind: true)
    }

    @RuntimeActor private func assertFollowingTurnedOffWhileAnAskIsOut(replyDuringTheRebind: Bool) async throws {
        let rebind = RebindGate()
        let running = try await start(vpn: true, rebind: rebind)
        running.harness.hold.arm(onQueueLabeled: ".platform-work") { name, values in name == "serve-dns" && values.count > 1 }
        running.harness.vpn.liveInterfaceNames = ["utun6"]
        running.harness.vpn.connectedInterfaceName = "utun6"
        running.harness.vpn.emit(.connected)
        await running.harness.hold.waitUntilReached()

        await rebind.arm()
        let reloading = try reload(running) { $0.dns.followVPNResolvers = false }
        for _ in 0..<500 where !(await rebind.holding) || running.host.dnsEntryHeldSet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(running.host.dnsEntryHeldSet?.rules, [], "the empty set waits for the pass")
        if replyDuringTheRebind {
            running.harness.hold.release()
            await running.host.deliveries.drain()
            await rebind.open()
        } else {
            await rebind.open()
            let rebound = try await running.eventually { running.host.orchestrator.snapshot.dnsRunState == .running }
            XCTAssertTrue(rebound)
            running.harness.hold.release()
        }
        await reloading.value
        await running.host.deliveries.drain()

        XCTAssertNil(running.host.dnsEntryHeldSet)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [])
        XCTAssertNil(running.machine.dnsEntryIntent?.tunnel)
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, "and the VPN's own DNS is first")

        running.harness.pushedResolvers.emit(PushedResolverReading(resolvers: [fullTunnel()]))
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests.filter { $0.tunnel != nil }.count, 1, "nothing names it again")
    }

    /// A DNS edit under a tunnel: a pass during the rebind has no port to ask with, and the restart's end asks with the new one.
    @RuntimeActor func testAPassDuringADNSEditsRebindAsksNothingAndTheRestartsEndAsks() async throws {
        let rebind = RebindGate()
        let running = try await start(vpn: true, rebind: rebind)
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.machine.dnsEntryIntent?.tunnel, tunnel)

        await rebind.arm()
        let reloading = try reload(running) { $0.dohProviders.append("http://127.0.0.1:9/dns-query") }
        for _ in 0..<500 where !(await rebind.holding) { try await Task.sleep(for: .milliseconds(10)) }
        let asked = running.machine.privilege.dnsEntryRequests.count
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests.count, asked)

        await rebind.open()
        await reloading.value
        await running.host.deliveries.drain()
        XCTAssertEqual(running.lines.filter { $0.hasPrefix("config.dns_restart") }, ["config.dns_restart reason=dns_section"])
        XCTAssertEqual(running.machine.dnsEntryIntent?.tunnel, tunnel)
        XCTAssertEqual(running.machine.dnsRelay.target, running.host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
    }

    // MARK: - Ending

    /// The entry goes while the forwarder still answers, so no lookup is lost in between.
    @RuntimeActor func testAStopEndsTheEntryBeforeTheForwarder() async throws {
        let running = try await start()
        running.harness.hold.arm(onQueueLabeled: ".platform-work") { name, _ in name == PrivilegedOperation.stopDNSRelay.rawValue }
        let stop = Task { await running.host.stopRuntime() }
        await running.harness.hold.waitUntilReached()
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
        running.harness.hold.release()
        await stop.value
        await running.host.deliveries.drain()

        XCTAssertNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertFalse(running.machine.dnsRelayRunning)
        XCTAssertEqual(running.entryLines.last, "dns.entry_withdrawn reason=stop")
        XCTAssertNil(running.host.dnsEntryCheck)
        let asked = running.machine.privilege.dnsEntryRequests.count
        running.harness.pushedResolvers.reportEntry(false)
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(running.machine.privilege.dnsEntryRequests.count, asked, "a stopped DNS asks for nothing")
    }

    @RuntimeActor func testManageSystemDNSOffEndsTheEntryAndKeepsTheForwarder() async throws {
        let running = try await start()
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: running.harness.environment)
        _ = await running.host.reloadConfiguration()
        XCTAssertNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertFalse(running.machine.dnsRelayRunning)
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertNil(running.host.snapshot()?.dnsError)

        try PlatformConfigPersistence.save(PlatformIntegrationConfig(manageSystemDNS: true), in: running.harness.environment)
        _ = await running.host.reloadConfiguration()
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey, "and turned on again, it is back")
    }

    /// The forwarder answers on, so the helper would keep the entry for as long as Conduit runs.
    @RuntimeActor func testASwitchOffTheHelperMissedIsTriedUntilItLands() async throws {
        let running = try await start { harness, _ in harness.dnsEntryCheckInterval = .milliseconds(150) }
        running.machine.privilege.failing = [.stopDNSRelay]
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: running.harness.environment)
        _ = await running.host.reloadConfiguration()
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        let again = try await running.eventually { running.machine.privilege.commands(matching: .stopDNSRelay).count > 2 }
        XCTAssertTrue(again)
        running.machine.privilege.failing = []
        let gone = try await running.eventually { running.machine.dnsEntryStore.ownKey == nil && running.host.dnsEntryCheck == nil }
        XCTAssertTrue(gone)
        XCTAssertEqual(running.lines.filter { $0.hasPrefix("dns.entry_failed operation=stop") }.count, 1)
    }

    @RuntimeActor func testTurningTheSwitchBackAfterAFailureLeavesTheMacAsItNowSays() async throws {
        let running = try await start(manages: false) { harness, _ in harness.dnsEntryCheckInterval = .milliseconds(150) }
        let turn = { (on: Bool) in
            try PlatformConfigPersistence.save(PlatformIntegrationConfig(manageSystemDNS: on), in: running.harness.environment)
            _ = await running.host.reloadConfiguration()
            await running.host.deliveries.drain()
        }
        running.machine.privilege.failsDNSEntry = true
        try await turn(true)
        try await turn(false)
        running.machine.privilege.failsDNSEntry = false
        XCTAssertEqual(running.host.dnsServing, .off)
        XCTAssertNil(running.host.dnsEntryCheck, "nothing goes on asking for the entry")

        try await turn(true)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        running.machine.privilege.failing = [.stopDNSRelay]
        try await turn(false)
        try await turn(true)
        running.machine.privilege.failing = []
        XCTAssertEqual(running.host.dnsServing, .entry)
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
    }

    /// The forwarder runs on after a switch-off, so a set that waited for the helper's answer must still reach it. No VPN event comes with
    /// this change of servers, so nothing else asks for a pass.
    @RuntimeActor func testServersThatChangeDuringASwitchOffStillReachTheForwarder() async throws {
        let running = try await start(vpn: true)
        await running.report(.connected, live: ["utun6"])
        running.harness.hold.arm(onQueueLabeled: ".platform-work") { name, _ in name == PrivilegedOperation.stopDNSRelay.rawValue }
        try PlatformConfigPersistence.save(PlatformIntegrationConfig(), in: running.harness.environment)
        let off = Task { _ = await running.host.reloadConfiguration() }
        await running.harness.hold.waitUntilReached()
        running.harness.pushedResolvers.emit(PushedResolverReading(resolvers: [PushedResolver(
            serviceID: vpn, searchOrder: 1, interface: "utun6", domains: ["corp.example"], servers: ["192.0.2.54"], overridesPrimary: true
        )]))
        let waits = try await running.eventually { running.host.dnsEntryHeldSet != nil && !running.host.dnsEntryRunning }
        XCTAssertTrue(waits, "the helper may still send the old server's names here")
        running.harness.hold.release()
        await off.value
        await running.host.deliveries.drain()
        XCTAssertNil(running.host.dnsEntryHeldSet)
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), ["192.0.2.54"])
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
    }

    // MARK: - An install from before decision 0082

    /// The launch puts the servers back when nobody answers for them; here it is refused, and the DNS Start does it once the entry is up.
    @RuntimeActor func testTheFirstDNSStartPutsTheReplacedServersBackAfterTheEntryIsUp() async throws {
        let running = try await start(replaced: true) { harness, locations in
            // Another Conduit seems to answer at launch, so nothing is put back then.
            harness.dnsProbe = FakeDNSProbe(answering: [53])
            locations.edit { XCTAssertEqual($0.services[0].dns["ServerAddresses"], .list(["127.0.0.1"])) }
        }
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
        XCTAssertEqual(try running.dns(1), .list(["192.0.2.2"]))
        XCTAssertFalse(PlatformStateJournal(fileURL: running.harness.environment.platformStateFile).hasRecords(for: .systemDNS))
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        XCTAssertFalse(running.host.systemDNSRecoveryDeclined)
        let writes = try running.locations.snapshot()
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(try running.locations.snapshot(), writes, "once")
    }

    /// The one put-back of a DNS start is not spent while the helper, which it needs, fails.
    @RuntimeActor func testServersGoBackOnceAFailingHelperAnswers() async throws {
        let running = try await start(replaced: true) { harness, locations in
            harness.machine.privilege.failsDNSEntry = true
            locations.refuseWrites(true)
        }
        XCTAssertEqual(try running.dns(0), .list(["127.0.0.1"]))
        running.machine.privilege.failsDNSEntry = false
        running.locations.refuseWrites(false)
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
    }

    @RuntimeActor func testARefusedRestoreIsTriedAgainAtTheNextDNSStart() async throws {
        let running = try await start(replaced: true) { _, locations in locations.refuseWrites(true) }
        XCTAssertEqual(try running.dns(0), .list(["127.0.0.1"]))
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey, "and DNS works meanwhile")
        running.locations.refuseWrites(false)
        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
    }

    @RuntimeActor func testAPutBackThatCannotReadTheSettingsSaysSo() async throws {
        let running = try await start(replaced: true) { _, locations in locations.refuseWrites(true) }
        let failures = { running.lines.filter { $0.hasPrefix("platform.location_failed operation=put_back reason=") }.count }
        XCTAssertEqual(failures(), 1, "a refused write")
        running.locations.refuseReads(true)
        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertEqual(failures(), 2)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        running.locations.refuseReads(false)
        running.locations.refuseWrites(false)
    }

    @RuntimeActor func testSettingsThatCannotBeReadAfterThePutBackAreReported() async throws {
        let running = try await start(replaced: true) { _, locations in locations.refuseWrites(true) }
        let locations = running.locations
        locations.refuseWrites(false)
        locations.beforeNextWrite { [unowned locations] in locations.refuseReads(true) }
        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertTrue(running.lines.contains("platform.location_failed operation=inspect reason=settings_unreadable"), "\(running.lines)")
        locations.refuseReads(false)
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
    }

    /// 127.0.0.1 with no record may be the user's own resolver, so it is named and left.
    @RuntimeActor func testAnUnrecordedLoopbackServiceIsReportedAndLeft() async throws {
        let running = try await start(replaced: true) { _, locations in
            locations.edit { $0.services[1].dns = ["ServerAddresses": .list(["127.0.0.1"])] }
        }
        XCTAssertEqual(try running.dns(1), .list(["127.0.0.1"]))
        await running.host.stopRuntime()
        XCTAssertEqual(try running.dns(1), .list(["127.0.0.1"]))
    }

    /// The record can be gone while the service is not.
    @RuntimeActor func testALoopbackServiceIsReportedWithoutAnyRecord() async throws {
        let running = try await start { _, locations in
            locations.edit { $0.services[1].dns = ["ServerAddresses": .list(["127.0.0.1"])] }
        }
        XCTAssertEqual(running.lines.filter { $0.hasPrefix("platform.dns_release_residue") }.count, 1, "\(running.lines)")
        XCTAssertEqual(try running.dns(1), .list(["127.0.0.1"]))
    }

    /// Decision 0082 item 10: nothing is served through a helper that has no entry, and the settings still go back.
    @RuntimeActor func testAnOlderHelperGetsNoFallbackAndTheSettingsGoBack() async throws {
        let running = try await start(replaced: true) { harness, _ in
            harness.dnsProbe = FakeDNSProbe(answering: [53])
            harness.machine.privilege.dnsEntryReply = .helperOutdated
        }
        XCTAssertEqual(running.host.snapshot()?.dnsError, "System DNS not applied: Manage system DNS needs a newer helper. Update it in Settings. The Mac uses the network's DNS. Conduit still checks its proxies' addresses itself.")
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
        XCTAssertFalse(running.machine.dnsRelayRunning)
        XCTAssertNil(running.machine.dnsEntryStore.ownKey)
    }

    /// A Stop that cannot put a service back keeps the relay and the forwarder for it, without the entry, until a DNS Start or a Stop
    /// that can.
    @RuntimeActor func testAKeptStopServesTheRelayWithoutTheEntryUntilTheNextDNSStart() async throws {
        let running = try await start(vpn: true, replaced: true) { _, locations in locations.refuseWrites(true) }
        await running.report(.connected, live: ["utun6"])
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)

        let kept = await running.host.stopDNS()
        XCTAssertEqual(kept.keptServing, [.dns])
        await running.host.deliveries.drain()
        XCTAssertNil(running.machine.dnsEntryStore.ownKey, "the Mac's own DNS is first again")
        XCTAssertEqual(running.machine.dnsRelay.target, running.host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertNotNil(running.host.dnsEntryCheck, "the relay is still checked for the service on it")
        running.host.requestDNSEntry(refresh: true)
        await running.host.deliveries.drain()
        XCTAssertNil(running.machine.dnsEntryStore.ownKey)

        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertEqual(running.machine.dnsEntryIntent?.tunnel, tunnel)
        XCTAssertNotNil(running.machine.dnsEntryStore.ownKey)
        running.locations.refuseWrites(false)
        await running.host.stopRuntime()
        XCTAssertEqual(try running.dns(0), .list(["192.0.2.1"]))
    }

    /// DNS alone: a Stop that keeps the forwarder serving keeps the VPN monitor and the tunnel's servers it routes internal names to.
    @RuntimeActor func testAKeptStopOfDNSAloneKeepsTheVPNsResolvers() async throws {
        let running = try await start(vpn: true, replaced: true, dnsOnly: true) { _, locations in locations.refuseWrites(true) }
        XCTAssertFalse(running.host.runtimeState().proxyIsUp)
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), [tunnelServer])

        let kept = await running.host.stopDNS()
        XCTAssertEqual(kept.keptServing, [.dns])
        await running.host.deliveries.drain()
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), [tunnelServer])

        await running.report(.disconnected(reason: .userInitiated), live: [])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [], "the monitor still reports the tunnel")
        running.locations.refuseWrites(false)
        await running.host.stopRuntime()
    }
}
