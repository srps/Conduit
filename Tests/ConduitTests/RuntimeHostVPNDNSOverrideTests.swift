// SPDX-License-Identifier: Apache-2.0
import NIOPosix
import XCTest
import ConduitShared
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

final class RuntimeHostVPNDNSOverrideTests: XCTestCase {
    private var harness: InteractiveHostHarness?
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

        @RuntimeActor var lines: [String] {
            host.orchestrator.eventLog.events.map { "\($0.event) \($0.detail ?? "")" }
        }

        @RuntimeActor func index(_ prefix: String) -> Int? {
            lines.firstIndex { $0.hasPrefix(prefix) }
        }

        @RuntimeActor func report(_ state: VPNObservedState, live: [String]) async {
            harness.vpn.liveInterfaceNames = live
            harness.vpn.connectedInterfaceName = live.first
            harness.vpn.emit(state)
            await host.deliveries.drain()
        }
    }

    private func fullTunnel() -> PushedResolver {
        PushedResolver(
            serviceID: "com.cisco.anyconnect", searchOrder: 1, interface: "utun6", domains: ["corp.example"],
            servers: [tunnelServer], overridesPrimary: true
        )
    }

    private func requireForwardingAudit() throws {
        let audited = AuditingPrivilegeClient(base: ScriptedVPNDNSOverrideClient(), eventSink: { _ in })
        XCTAssertNotEqual(try audited.vpnDNSOverride(.status), .unsupported)
    }

    /// `locations` restores system DNS through location recovery, which can keep the relay serving; `dnsOnly` starts DNS alone.
    @RuntimeActor private func start(
        override client: ScriptedVPNDNSOverrideClient?, locations: FakeNetworkLocationStore? = nil, dnsOnly: Bool = false,
        rebind: RebindGate? = nil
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
        let harness = try InteractiveHostHarness(config: config, platform: PlatformIntegrationConfig(manageSystemDNS: true))
        self.harness = harness
        harness.dnsForwarderTuning = SplitDNSProbe.tuning([tunnelServer: corp.port])
        harness.pushedResolvers.primedReading = PushedResolverReading(resolvers: [fullTunnel()])
        harness.vpnDNSOverride = client
        harness.locationStore = locations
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
        if dnsOnly {
            _ = try await host.startDNS()
        } else {
            try await host.startRuntime()
        }
        await host.deliveries.drain()
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertTrue(host.vpnDNSOverrideRelayServing, "the health timer watches the relay")
        return Running(host: host, harness: harness)
    }

    @RuntimeActor func testAHelperWithoutTheFeatureLeavesTheVPNKeyAlone() async throws {
        let running = try await start(override: nil)

        await running.report(.connected, live: ["utun6"])

        XCTAssertNotNil(running.index("dns.split_table_changed detected_domains=1"))
        XCTAssertEqual(running.lines.filter { $0.hasPrefix("dns.vpn_override_") }, [])
        XCTAssertEqual(running.host.vpnDNSOverride.support, .unsupported)
    }

    @RuntimeActor func testTheArmLandsAfterTheTunnelsServersAreInUse() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let running = try await start(override: client)

        await running.report(.connected, live: ["utun6"])

        XCTAssertEqual(client.requests.first, .arm(service: "com.cisco.anyconnect", servers: [tunnelServer]))
        let set = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=1"))
        let armed = try XCTUnwrap(running.index("dns.vpn_override_armed service=com.cisco.anyconnect servers=1"))
        let published = try XCTUnwrap(running.index("dns.vpn_override_published service=com.cisco.anyconnect"))
        XCTAssertLessThan(set, armed)
        XCTAssertLessThan(armed, published)
    }

    @RuntimeActor func testAFailedArmIsSettledByTheNextStatusAndSentAgain() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        client.script(.fail)
        let running = try await start(override: client)
        let arms = { client.requests.filter { if case .arm = $0 { true } else { false } }.count }

        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(arms(), 1)
        for _ in 0..<50 { await Task.yield() }
        await running.host.deliveries.drain()
        XCTAssertEqual(arms(), 1, "a failure triggers no pass of its own")
        XCTAssertTrue(running.host.vpnDNSOverride.mayArm, "an arm with no reply may be held")

        running.host.requestVPNDNSOverrideRun(pollStatus: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(arms(), 2)
    }

    @RuntimeActor func testADisconnectDisarmsBeforeTheSetDrops() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let running = try await start(override: client)
        await running.report(.connected, live: ["utun6"])

        await running.report(.disconnected(reason: .userInitiated), live: [])

        let disarmed = try XCTUnwrap(running.index("dns.vpn_override_disarmed reason=gate"))
        let dropped = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=0"))
        XCTAssertLessThan(disarmed, dropped, "the default resolver leaves the relay before the tunnel's servers do")
        XCTAssertNil(client.arm)
    }

    @RuntimeActor func testManageSystemDNSOffDisarmsBeforeSystemDNSIsRestored() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let running = try await start(override: client)
        await running.report(.connected, live: ["utun6"])
        let before = running.lines.count

        _ = await running.host.perform(
            .clearSystemDNS, config: running.host.config, previousConfig: running.host.config,
            platform: PlatformIntegrationConfig(), previousPlatform: running.host.platformConfig
        )

        let after = Array(running.lines.dropFirst(before))
        let disarmed = try XCTUnwrap(after.firstIndex { $0.hasPrefix("dns.vpn_override_disarmed reason=manage_off") })
        if let relayStop = after.firstIndex(where: { $0.contains("command=stop-dns-relay outcome=requested") }) {
            XCTAssertLessThan(disarmed, relayStop)
        }
        XCTAssertNil(client.arm)
    }

    @RuntimeActor func testASetHeldWhileAnArmIsOutIsDecidedOnAgainBeforeItIsApplied() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let running = try await start(override: client)
        let applying = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        client.onEachCall { request in
            guard case .arm = request else { return }
            applying.signal()
            proceed.wait()
        }
        running.harness.vpn.liveInterfaceNames = ["utun6"]
        running.harness.vpn.connectedInterfaceName = "utun6"
        running.harness.vpn.emit(.connected)
        await Self.block(on: applying)

        running.harness.vpn.liveInterfaceNames = []
        running.harness.vpn.connectedInterfaceName = nil
        running.harness.vpn.emit(.disconnected(reason: .userInitiated))
        for _ in 0..<500 where running.host.vpnDNSOverrideHeldSet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(running.host.vpnDNSOverrideHeldSet, "the empty set waits for the pass")
        proceed.signal()
        await running.host.deliveries.drain()

        let armed = try XCTUnwrap(running.index("dns.vpn_override_armed"))
        let disarmed = try XCTUnwrap(running.index("dns.vpn_override_disarmed reason=gate"))
        let dropped = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=0"))
        XCTAssertLessThan(armed, disarmed)
        XCTAssertLessThan(disarmed, dropped, "the disarm lands before the forwarder loses the tunnel's servers")
        XCTAssertNil(client.arm)
        XCTAssertNil(running.host.vpnDNSOverrideHeldSet)
    }

    /// Following turned off while an arm is out (decision 0059): the empty set waits for the pass, the pass disarms before the
    /// forwarder loses the tunnel's servers, and the observer's reading, which still names the tunnel, arms nothing again. Here
    /// the arm's reply lands after the edit's DNS restart has rebound, so the pass withholds for `not_in_use`.
    @RuntimeActor func testFollowingTurnedOffWhileAnArmIsOutDisarmsBeforeTheSetDropsAndNeverRearms() async throws {
        try await assertFollowingTurnedOffWhileAnArmIsOut(replyDuringTheRebind: false, disarm: "not_in_use")
    }

    /// The same edit with the arm's reply landing while the restart's rebind is held (#403): the forwarder is not running, so
    /// the pass withholds for `relay_not_serving`, still before the set drops, and the pass after the restart arms nothing.
    @RuntimeActor func testFollowingTurnedOffWithTheArmsReplyDuringTheRebindDisarmsBeforeTheSetDropsAndNeverRearms() async throws {
        try await assertFollowingTurnedOffWhileAnArmIsOut(replyDuringTheRebind: true, disarm: "relay_not_serving")
    }

    @RuntimeActor private func assertFollowingTurnedOffWhileAnArmIsOut(replyDuringTheRebind: Bool, disarm reason: String) async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let rebind = RebindGate()
        let running = try await start(override: client, rebind: rebind)
        let applying = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        client.onEachCall { request in
            guard case .arm = request else { return }
            applying.signal()
            proceed.wait()
        }
        running.harness.vpn.liveInterfaceNames = ["utun6"]
        running.harness.vpn.connectedInterfaceName = "utun6"
        running.harness.vpn.emit(.connected)
        await Self.block(on: applying)
        client.onEachCall { _ in }

        await rebind.arm()
        var edited = try ProxyConfigPersistence.load(in: running.harness.environment, allowMissing: false)
        edited.dns.followVPNResolvers = false
        try ProxyConfigPersistence.save(edited, in: running.harness.environment)
        let reload = Task { @RuntimeActor in await running.host.reloadConfiguration() }
        for _ in 0..<500 where !(await rebind.holding) || running.host.vpnDNSOverrideHeldSet == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(running.host.vpnDNSOverrideHeldSet?.rules, [], "the empty set waits for the pass")
        XCTAssertNotEqual(running.host.orchestrator.snapshot.dnsRunState, .running, "the restart's rebind is held")
        if replyDuringTheRebind {
            proceed.signal()
            await running.host.deliveries.drain()
            await rebind.open()
            _ = await reload.value
        } else {
            await rebind.open()
            for _ in 0..<500 where running.host.orchestrator.snapshot.dnsRunState != .running {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
            // The reload ends by moving the relay, which waits its turn on the queue the arm holds (decision 0073).
            proceed.signal()
            _ = await reload.value
        }
        await running.host.deliveries.drain()

        let armed = try XCTUnwrap(running.index("dns.vpn_override_armed"))
        let disarms = running.lines.filter { $0.hasPrefix("dns.vpn_override_disarmed") }
        XCTAssertEqual(disarms, ["dns.vpn_override_disarmed reason=\(reason)"])
        let disarmed = try XCTUnwrap(running.index("dns.vpn_override_disarmed"))
        let dropped = try XCTUnwrap(running.index("dns.split_table_changed detected_domains=0"))
        XCTAssertLessThan(armed, disarmed)
        XCTAssertLessThan(disarmed, dropped, "the disarm lands before the forwarder loses the tunnel's servers")
        XCTAssertNil(client.arm)
        XCTAssertNil(running.host.vpnDNSOverrideHeldSet)

        running.harness.pushedResolvers.emit(PushedResolverReading(resolvers: [fullTunnel()]))
        running.host.requestVPNDNSOverrideRun(pollStatus: true)
        await running.host.deliveries.drain()
        XCTAssertEqual(client.requests.filter { if case .arm = $0 { true } else { false } }.count, 1, "nothing arms again")
        XCTAssertNil(client.arm)
    }

    /// A DNS edit restarts the forwarder. A pass during the rebind disarms for `relay_not_serving`, and the restart's end asks
    /// for the pass that arms again, rather than leaving the override off until the next health reading.
    @RuntimeActor func testAPassDuringADNSEditsRebindDisarmsAndTheRestartsEndArmsAgain() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let rebind = RebindGate()
        let running = try await start(override: client, rebind: rebind)
        await running.report(.connected, live: ["utun6"])
        let target = VPNResolverOverrideArm(service: "com.cisco.anyconnect", servers: [tunnelServer])
        XCTAssertEqual(client.arm, target)

        await rebind.arm()
        var edited = try ProxyConfigPersistence.load(in: running.harness.environment, allowMissing: false)
        edited.dohProviders.append("http://127.0.0.1:9/dns-query")
        try ProxyConfigPersistence.save(edited, in: running.harness.environment)
        let reload = Task { @RuntimeActor in await running.host.reloadConfiguration() }
        for _ in 0..<500 where !(await rebind.holding) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotEqual(running.host.orchestrator.snapshot.dnsRunState, .running, "the rebind is held")
        running.host.requestVPNDNSOverrideRun(pollStatus: false)
        await running.host.deliveries.drain()
        XCTAssertNotNil(running.index("dns.vpn_override_disarmed reason=relay_not_serving"))
        XCTAssertNil(client.arm)

        await rebind.open()
        _ = await reload.value
        await running.host.deliveries.drain()
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertEqual(running.lines.filter { $0.hasPrefix("config.dns_restart") }, ["config.dns_restart reason=dns_section"])
        XCTAssertEqual(client.arm, target, "the restart's end arms again, with no health reading")
    }

    /// Off the RuntimeActor: the host's pass runs while this waits.
    nonisolated private static func block(on semaphore: DispatchSemaphore) async {
        await Task.detached { wait(on: semaphore) }.value
    }

    nonisolated private static func wait(on semaphore: DispatchSemaphore) {
        semaphore.wait()
    }

    @RuntimeActor func testStopDisarmsBeforeTheRelayStops() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let running = try await start(override: client)
        await running.report(.connected, live: ["utun6"])
        let before = running.lines.count

        await running.host.stopRuntime()
        await running.host.deliveries.drain()

        let after = Array(running.lines.dropFirst(before))
        let disarmed = try XCTUnwrap(after.firstIndex { $0.hasPrefix("dns.vpn_override_disarmed reason=stop") })
        if let relayStop = after.firstIndex(where: { $0.contains("command=stop-dns-relay outcome=requested") }) {
            XCTAssertLessThan(disarmed, relayStop)
        }
        XCTAssertNil(client.arm)
    }

    /// A Stop whose restore is refused keeps the relay and rearms its health timer for the service still on it, but the Stop's fence
    /// keeps the override disarmed until the next DNS Start.
    @RuntimeActor func testAKeptStopKeepsTheOverrideDisarmedUntilTheNextDNSStart() async throws {
        try requireForwardingAudit()
        let client = ScriptedVPNDNSOverrideClient()
        let locations = NetworkLocationFixture.store()
        let running = try await start(override: client, locations: locations)
        await running.report(.connected, live: ["utun6"])
        XCTAssertNotNil(client.arm)
        locations.refuseWrites(true)

        let kept = await running.host.stopDNS()
        XCTAssertEqual(kept.keptServing, [.dns])
        XCTAssertNotNil(running.host.dnsHealthTimer, "the relay's probe still runs for the service on it")
        running.host.handleDNSHealthResult(alive: true, armedBy: running.host.lanes.dns.observationToken)
        await running.host.deliveries.drain()
        XCTAssertNil(client.arm, "a good reading after the Stop does not put the relay back in front of the VPN")

        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertEqual(client.arm, VPNResolverOverrideArm(service: "com.cisco.anyconnect", servers: [tunnelServer]),
                       "the DNS Start puts the relay back in front of the VPN")
        locations.refuseWrites(false)
        await running.host.stopRuntime()
    }

    /// DNS alone: a Stop that keeps the forwarder serving keeps the VPN monitor and the tunnel's servers it routes internal names to.
    @RuntimeActor func testAKeptStopOfDNSAloneKeepsTheVPNsResolvers() async throws {
        let locations = NetworkLocationFixture.store()
        let running = try await start(override: nil, locations: locations, dnsOnly: true)
        XCTAssertFalse(running.host.runtimeState().proxyIsUp)
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), [tunnelServer])
        locations.refuseWrites(true)

        let kept = await running.host.stopDNS()
        XCTAssertEqual(kept.keptServing, [.dns])
        await running.host.deliveries.drain()
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules.flatMap(\.servers), [tunnelServer])

        await running.report(.disconnected(reason: .userInitiated), live: [])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [], "the monitor still reports the tunnel")
        locations.refuseWrites(false)
        await running.host.stopRuntime()
    }
}
