// SPDX-License-Identifier: Apache-2.0
import NIOCore
import NIOPosix
import XCTest
import ConduitShared
@testable import ConduitControl
@testable import ConduitRuntime
@testable import PlatformMac
@testable import ProxyKernel

/// Split DNS follows the resolvers a connected VPN pushes (decision 0044), through the actual host over a
/// `FakeMachine`, a fake VPN observer and a fake pushed-resolver observer. `192.0.2.53` reaches the tunnel's fake
/// server, `192.0.2.54` the manual entry's and `192.0.2.1` the network's own.
final class RuntimeHostSplitDNSTests: XCTestCase {
    private var harness: InteractiveHostHarness?
    private let corpIP = "198.51.100.10"
    private let manualIP = "198.51.100.20"
    private let publicIP = "203.0.113.7"
    private let networkIP = "203.0.113.40"
    private let office = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["192.0.2.1"], domains: ["corp.example"])

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    private struct Running {
        let host: RuntimeHost
        let harness: InteractiveHostHarness
        let corp: FakeSplitDNSServer
        let manual: FakeSplitDNSServer
        let network: FakeSplitDNSServer
        let doh: AnsweringDoHProvider

        @RuntimeActor var port: Int { host.orchestrator.snapshot.bindings.dnsPort ?? 0 }

        @RuntimeActor func events(_ name: String) -> [String] {
            host.orchestrator.eventLog.events.filter { $0.event == name }.map { $0.detail ?? "" }
        }

        /// Emits a VPN report with the live tunnels the observer names beside it, and waits for the host to take it.
        @RuntimeActor func report(_ state: VPNObservedState, live: [String]) async {
            harness.vpn.liveInterfaceNames = live
            harness.vpn.connectedInterfaceName = live.first
            harness.vpn.emit(state)
            await host.deliveries.drain()
        }

        @RuntimeActor func push(_ reading: PushedResolverReading) async {
            harness.pushedResolvers.emit(reading)
            await host.deliveries.drain()
        }

        /// Saves `dns.followVPNResolvers` and reloads, which restarts the forwarder as any DNS edit does.
        @RuntimeActor func follow(_ on: Bool) async throws {
            var edited = try ProxyConfigPersistence.load(in: harness.environment, allowMissing: false)
            edited.dns.followVPNResolvers = on
            try ProxyConfigPersistence.save(edited, in: harness.environment)
            await host.reloadConfiguration()
            await host.deliveries.drain()
            XCTAssertEqual(host.orchestrator.config.dns.followVPNResolvers, on)
        }
    }

    private func corp(on interface: String = "utun6", service: String = "com.cisco.anyconnect") -> PushedResolver {
        PushedResolver(
            serviceID: service, searchOrder: 1, interface: interface, domains: ["corp.example"], servers: ["192.0.2.53"],
            overridesPrimary: true
        )
    }

    /// A started host with the DNS forwarder on an ephemeral port.
    @RuntimeActor private func start(
        entries: [DomainDNSEntry] = [],
        platform: PlatformIntegrationConfig = PlatformIntegrationConfig(),
        primed: PushedResolverReading? = nil,
        silentDoH: Bool = false,
        instantPathSettle: Bool = false,
        trustHoldWait: TimeAmount? = nil,
        configure: (inout ProxyConfig) -> Void = { _ in }
    ) async throws -> Running {
        let group = MultiThreadedEventLoopGroup.singleton
        let corp = try await FakeSplitDNSServer.start(domain: "corp.example", ip: corpIP)
        let manual = try await FakeSplitDNSServer.start(domain: "corp.example", ip: manualIP)
        let network = try await FakeSplitDNSServer.start(domain: "", ip: networkIP, matchingEverything: true)
        let doh = try await AnsweringDoHProvider.start(group: group, ip: publicIP, silent: silentDoH)
        addTeardownBlock {
            await corp.stop()
            await manual.stop()
            await network.stop()
            await doh.channel.closeForTest()
        }
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.localPACEnabled = false
        config.pacRoutingEnabled = false
        config.upstreams = [UpstreamProxy(name: "Synthetic", host: "127.0.0.1", port: 9, priority: 0)]
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        config.dnsEntries = entries
        config.dohProviders = ["http://127.0.0.1:\(doh.port)/dns-query"]
        configure(&config)
        let harness = try InteractiveHostHarness(config: config, platform: platform)
        self.harness = harness
        var tuning = SplitDNSProbe.tuning(["192.0.2.53": corp.port, "192.0.2.54": manual.port, "192.0.2.1": network.port])
        tuning.dohRequestTimeout = 0.3
        if let trustHoldWait { tuning.networkTrustHoldWait = trustHoldWait }
        harness.dnsForwarderTuning = tuning
        harness.pushedResolvers.primedReading = primed
        if instantPathSettle { harness.networkPathSettle = NetworkPathSettle(interval: .zero) { _ in } }
        let host = try await harness.makeHost()
        try await host.startRuntime()
        await host.deliveries.drain()
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        return Running(host: host, harness: harness, corp: corp, manual: manual, network: network, doh: doh)
    }

    @RuntimeActor func testAPrimedReadingAndConnectedApplyTheSetOnce() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))

        await running.report(.connected, live: ["utun6"])

        XCTAssertEqual(running.events("dns.split_table_changed"), ["detected_domains=1 manual_domains=0 rules=1 reason=vpn_connected"])
        XCTAssertEqual(running.events("dns.split_detected"), ["interface=utun6 domains=corp.example servers=1 outcome=applied"])
        let row = DetectedSplitDNSDisplay.Row(interface: "utun6", domains: ["corp.example"], servers: ["192.0.2.53"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .init(state: .inUse, rows: [row]))
        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(answer, corpIP)
        XCTAssertFalse(running.host.orchestrator.eventLog.events.contains { $0.event == "config.dns_restart" })
    }

    @RuntimeActor func testTheSetReachesAClientThroughTheControlSnapshot() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        let composition = RuntimeControlComposition(
            host: running.host, limits: try RuntimeServiceFixtures.hostLimits(), timing: .system, scheduling: TaskOwnerScheduling()
        )
        let client = try makeFramedRuntimeClient(
            transport: composition.transport, limits: ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
        )
        await running.report(.connected, live: ["utun6"])

        let snapshot = try await client.readSnapshot(deadline: .after(.seconds(30), from: ContinuousClock.now))

        XCTAssertEqual(snapshot.detectedSplitDNS, ControlDetectedSplitDNS(state: .inUse, rows: [
            ControlDetectedSplitDNSRow(interface: "utun6", domains: ["corp.example"], servers: ["192.0.2.53"]),
        ]))
    }

    @RuntimeActor func testDisconnectedWithholdsTheSetAndLeavesTheManualEntry() async throws {
        let running = try await start(
            entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.54"])],
            primed: PushedResolverReading(resolvers: [corp()])
        )
        await running.report(.connected, live: ["utun6"])
        let onVPN = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(onVPN, corpIP, "the detected server comes before the manual one")

        await running.report(.disconnected(reason: .userInitiated), live: [])
        let offVPN = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)

        XCTAssertEqual(offVPN, manualIP)
        XCTAssertEqual(running.corp.queryCount("host.corp.example"), 1, "the tunnel's server is not asked once it is down")
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=1 rules=1 reason=vpn_disconnected")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=cleared")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .idle)
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.rows.count, 1, "the last reading stays on display")
    }

    @RuntimeActor func testALANLaunchResolvesAManualEntryThroughItsServer() async throws {
        let running = try await start(entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.54"])])
        await running.report(.disconnected(reason: .userInitiated), live: [])

        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)

        XCTAssertEqual(answer, manualIP)
        XCTAssertEqual(running.events("dns.split_table_changed"), [], "nothing was detected, so nothing was pushed")
        XCTAssertEqual(running.doh.requestCount(), 0)
    }

    /// Following off (decision 0059): the observer still reads the network, so a trusted network matches and DoH's
    /// silence falls back to the network's server, while the tunnel in the same reading adds no rule, is not reported
    /// and leaves the VPN DNS override nothing to arm, even with the VPN connected.
    @RuntimeActor func testWithFollowingOffTheNetworkIsStillReadAndNoTunnelIsFollowed() async throws {
        let office = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["192.0.2.1"], domains: ["corp.example"])
        let odd = PushedResolverRejection(serviceID: "odd", interface: "utun6", value: "bad domain", reason: .invalidDomain)
        let running = try await start(
            primed: PushedResolverReading(resolvers: [corp()], rejections: [odd], network: office), silentDoH: true
        ) {
            $0.dns.followVPNResolvers = false
            $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: ["192.0.2.1"], domains: ["corp.example"])]
        }
        await running.report(.connected, live: ["utun6"])

        XCTAssertTrue(running.harness.pushedResolvers.isObserving)
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"])
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.network.name, "Office")
        XCTAssertEqual(running.events("dns.trusted_network_changed"), ["network=Office source=user servers=1 domains=1"])
        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .none)
        XCTAssertEqual(running.host.vpnDNSOverrideInputs().reading, PushedResolverReading(), "0049 sees no tunnel")

        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)

        XCTAssertEqual(answer, networkIP, "the name took the public path and DoH's silence fell back to the network")
        XCTAssertEqual(running.network.queryCount("host.corp.example"), 1)
        XCTAssertEqual(running.corp.totalQueries, 0, "the tunnel's server is not asked")
        XCTAssertEqual(running.events("dns.network_resolver_fallback").count, 1)
        for name in ["dns.split_table_changed", "dns.split_detected", "dns.split_resolver_ignored"] {
            XCTAssertEqual(running.events(name), [], name)
        }
        XCTAssertFalse(running.host.orchestrator.eventLog.events.contains { $0.event.hasPrefix("dns.vpn_override_") })
    }

    /// #387: a trusted match made on network A is dropped after waking on network B when no store notification
    /// arrives. The wake asks the observer for a reading, and the reading takes the normal path: the network's servers,
    /// the trust re-evaluation and their events.
    @RuntimeActor func testATrustedMatchOnOneNetworkIsDroppedAfterWakingOnAnotherWithNoStoreNotification() async throws {
        let office = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["192.0.2.1"], domains: ["corp.example"])
        let home = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["198.51.100.1"], domains: [])
        let running = try await start(primed: PushedResolverReading(network: office)) {
            $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: ["192.0.2.1"], domains: ["corp.example"])]
        }
        await running.report(.disconnected(reason: .userInitiated), live: [])
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.network.name, "Office", "precondition: trusted on A")
        running.harness.pushedResolvers.reconciledReading = PushedResolverReading(network: home)

        running.harness.wake.emitWake()
        await running.host.deliveries.drain()

        XCTAssertEqual(running.harness.pushedResolvers.reconcileRequests.last, .systemWake)
        XCTAssertNil(running.host.orchestrator.networkTrust.match, "the stale match on A is gone")
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["198.51.100.1"])
        XCTAssertEqual(running.events("dns.network_resolver_changed").last, "interface=en0 servers=1 domains=0 skipped=0")
        XCTAssertEqual(running.events("dns.trusted_network_changed"), [
            "network=Office source=user servers=1 domains=1", "network=none source=none servers=1 domains=0",
        ])
    }

    /// Decision 0061, with trust-first-after-wake on: after a wake a public name waits for the wake's own reading of the
    /// network's DNS instead of going to the server the stale match names. The reading finds the same office, so the
    /// match stands and the name is asked of it first.
    @RuntimeActor func testAfterAWakeNoNameGoesToTheNetworkBeforeTheWakesReadingLandsAndTrustReturnsWhenItMatches() async throws {
        let running = try await startTrustedOfficeAfterWake()
        let port = running.port
        async let lookup = SplitDNSProbe.resolve("www.example.com", port: port)
        try await waitForAWaitingLookup(running)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(running.network.totalQueries, 0, "no query reaches the network's server before its fresh reading")
        XCTAssertEqual(running.doh.requestCount(), 0, "the lookup waits rather than going on untrusted")

        running.harness.pushedResolvers.completeHeldRead(nil)
        let answer = try await lookup
        await running.host.deliveries.drain()

        XCTAssertEqual(answer, networkIP, "the unchanged reading keeps the match, so the office is asked first")
        XCTAssertEqual(running.network.queryCount("www.example.com"), 1)
        XCTAssertEqual(running.doh.requestCount(), 0)
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .open)
        XCTAssertEqual(running.events("dns.network_trust_restored"), ["reason=system_wake network=Office"])
        XCTAssertEqual(running.events("dns.trusted_network_changed").count, 1, "the match itself never changed")
    }

    /// The wake's reading finds another network: the match goes, and the office's server is never asked.
    @RuntimeActor func testAfterAWakeOnAnotherNetworkTheOldNetworksServerIsNeverAsked() async throws {
        let running = try await startTrustedOfficeAfterWake()
        let port = running.port
        async let lookup = SplitDNSProbe.resolve("www.example.com", port: port)
        try await waitForAWaitingLookup(running)

        running.harness.pushedResolvers.completeHeldRead(PushedResolverReading(network: NetworkResolver(
            serviceID: "wifi", interface: "en0", servers: ["198.51.100.1"], domains: []
        )))
        let answer = try await lookup
        await running.host.deliveries.drain()

        XCTAssertEqual(answer, publicIP, "untrusted, the public name took DoH")
        XCTAssertEqual(running.network.totalQueries, 0, "the previous network's server was never asked")
        XCTAssertNil(running.host.orchestrator.networkTrust.match)
        XCTAssertEqual(running.events("dns.network_trust_restored"), ["reason=system_wake network=none"])
    }

    /// No reading within the bound: the hold expires and fails closed, so lookups go on untrusted without waiting, never
    /// on the stale match, until the reading lands and restores it.
    @RuntimeActor func testAHoldWithNoReadingExpiresUntrustedAndTheReadingRestoresTrustLater() async throws {
        let running = try await startTrustedOfficeAfterWake(trustHoldWait: .milliseconds(100))
        for _ in 0..<200 where running.events("dns.network_trust_hold_expired").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(running.events("dns.network_trust_hold_expired"), ["reason=system_wake network=Office waited_ms=100"])
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .expired)

        let expired = try await SplitDNSProbe.resolve("expired.example.com", port: running.port)
        XCTAssertEqual(expired, publicIP, "past the bound the stale match is not used")
        XCTAssertEqual(running.network.totalQueries, 0)

        running.harness.pushedResolvers.completeHeldRead(nil)
        await running.host.deliveries.drain()
        let restored = try await SplitDNSProbe.resolve("restored.example.com", port: running.port)

        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .open)
        XCTAssertEqual(restored, networkIP, "the reading restored the match within the wake's window")
        XCTAssertEqual(running.network.queryCount("restored.example.com"), 1)
        XCTAssertEqual(running.events("dns.network_trust_restored"), ["reason=system_wake network=Office"])
    }

    /// A proxy's name waiting on the hold routes on the table the ending reading leaves: here that reading brings the
    /// tunnel's pushed resolvers, so the name goes to the tunnel's server, not to the network the stale table named.
    @RuntimeActor func testAProxyNameWaitingOnTheHoldGoesToTheServersTheEndingReadingPushed() async throws {
        let running = try await startTrustedOfficeAfterWake { $0.upstreams[0].host = "proxy.corp.example" }
        let answer = try await resolveWhileTheEndingReadingPushes("proxy.corp.example", running)

        XCTAssertEqual(answer, corpIP, "the pushed server answered the proxy's name")
        XCTAssertEqual(running.network.totalQueries, 0, "the network's server was not asked for the proxy's name")
        XCTAssertEqual(running.events("dns.network_trust_restored").count, 1)
    }

    /// The same for a name that would have gone to the network first after the wake (decision 0058 item 12): once the
    /// ending reading's rules cover it, it is an internal name, so it goes to the tunnel's server and not to DoH.
    @RuntimeActor func testANameWaitingToAskTheNetworkFirstGoesToTheServersTheEndingReadingPushed() async throws {
        let running = try await startTrustedOfficeAfterWake()
        let answer = try await resolveWhileTheEndingReadingPushes("app.corp.example", running)

        XCTAssertEqual(answer, corpIP, "the pushed server answered the name its rules now cover")
        XCTAssertEqual(running.doh.requestCount(), 0, "the newly internal name did not go to DoH")
        XCTAssertEqual(running.network.totalQueries, 0)
    }

    /// When the 0049 pass holds the ending reading's set, the hold stays until that pass applies the set, so a released
    /// lookup never routes on the table from before the reading.
    @RuntimeActor func testAHoldEndedByAReadingWhoseSetThe0049PassHoldsOpensOnlyOnceThatSetIsApplied() async throws {
        let running = try await startTrustedOfficeAfterWake {
            $0.upstreams[0].host = "proxy.corp.example"
        }
        await running.report(.connected, live: ["utun6"])
        running.host.vpnDNSOverrideRunning = true
        let port = running.port
        async let lookup = SplitDNSProbe.resolve("proxy.corp.example", port: port)
        try await waitForAWaitingLookup(running)

        running.harness.pushedResolvers.completeHeldRead(PushedResolverReading(resolvers: [corp()], network: office))
        await running.host.deliveries.drain()
        XCTAssertNotNil(running.host.vpnDNSOverrideHeldSet, "precondition: the pass holds the reading's set")
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .waiting, "the hold waits for the held set")
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.waiterCount, 1)

        running.host.vpnDNSOverrideRunning = false
        await running.host.runVPNDNSOverride(pollStatus: false)
        let answer = try await lookup

        XCTAssertNil(running.host.vpnDNSOverrideHeldSet)
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .open)
        XCTAssertEqual(answer, corpIP, "the released lookup went to the servers the held set brought")
        XCTAssertEqual(running.network.totalQueries, 0)
        XCTAssertEqual(running.events("dns.network_trust_restored"), ["reason=system_wake network=Office"])
    }

    /// With the tunnel connected before the lookup, so no transport reset re-runs it, resolves `name` while it waits on
    /// the hold, then ends the hold with a reading that brings the tunnel's pushed resolvers for corp.example.
    @RuntimeActor private func resolveWhileTheEndingReadingPushes(_ name: String, _ running: Running) async throws -> String? {
        await running.report(.connected, live: ["utun6"])
        let port = running.port
        async let lookup = SplitDNSProbe.resolve(name, port: port)
        try await waitForAWaitingLookup(running)

        running.harness.pushedResolvers.completeHeldRead(PushedResolverReading(resolvers: [corp()], network: office))
        let answer = try await lookup
        await running.host.deliveries.drain()
        return answer
    }

    @RuntimeActor private func waitForAWaitingLookup(_ running: Running) async throws {
        for _ in 0..<500 where running.host.orchestrator.networkTrustHold.waiterCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.waiterCount, 1, "the lookup waits on the hold")
    }

    /// A host trusted by the office network with trust-first-after-wake on, just woken, the wake's reading held.
    /// Give the test time to submit the lookup and release the reading even on a busy runner. The expiry test supplies
    /// its own short deadline. The production two-second hold can expire before a delayed lookup reaches it (#505).
    @RuntimeActor private func startTrustedOfficeAfterWake(
        trustHoldWait: TimeAmount = .seconds(30), configure: (inout ProxyConfig) -> Void = { _ in }
    ) async throws -> Running {
        let running = try await start(primed: PushedResolverReading(network: office), trustHoldWait: trustHoldWait) {
            $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: ["192.0.2.1"], domains: ["corp.example"])]
            $0.dns.trustedNetworkDNSFirstAfterWake = true
            configure(&$0)
        }
        await running.report(.disconnected(reason: .userInitiated), live: [])
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.network.name, "Office", "precondition: trusted")
        running.harness.pushedResolvers.holdsRequestedReads = true

        running.harness.wake.emitWake()
        await running.host.deliveries.drain()

        XCTAssertTrue(running.harness.pushedResolvers.hasHeldRead, "the wake asked for a reading")
        XCTAssertEqual(running.events("dns.network_trust_withheld"), ["reason=system_wake network=Office"])
        XCTAssertTrue(running.events("dns.transports_reset").contains { $0.contains("source=system_wake") }, "the window is open")
        return running
    }

    /// A settled path change asks the observer for a reading too, and a network it finds is matched afresh.
    @RuntimeActor func testASettledPathChangeReadsTheNetworkAndMatchesItAfresh() async throws {
        let office = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["192.0.2.1"], domains: ["corp.example"])
        let home = NetworkResolver(serviceID: "wifi", interface: "en0", servers: ["198.51.100.1"], domains: [])
        let running = try await start(primed: PushedResolverReading(network: home), instantPathSettle: true) {
            $0.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: ["192.0.2.1"], domains: ["corp.example"])]
        }
        XCTAssertNil(running.host.orchestrator.networkTrust.match)
        running.harness.pushedResolvers.reconciledReading = PushedResolverReading(network: office)

        running.harness.networkPath.emit(NetworkPathState(
            status: .satisfied, interfaces: [.init(name: "en0", type: "wifi")], gateways: ["192.0.2.254"],
            supportsIPv4: true, supportsIPv6: false, supportsDNS: true
        ))
        for _ in 0..<500 where running.harness.pushedResolvers.reconcileRequests.count == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await running.host.deliveries.drain()

        XCTAssertEqual(running.harness.pushedResolvers.reconcileRequests.last, .networkPath)
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.network.name, "Office")
        XCTAssertEqual(running.events("dns.network_trust_withheld").first, "reason=network_path network=none")
        XCTAssertEqual(running.events("dns.network_trust_restored").last, "reason=network_path network=Office")
        XCTAssertEqual(running.host.orchestrator.networkTrustHold.current, .open)
    }

    /// The real observer delivers only a reading that differs from the last, so turning following back on must
    /// evaluate the reading it already has: nothing else would bring the tunnel's resolvers back.
    @RuntimeActor func testFollowingOffAndOnAgainRestoresTheSetWithNoNewReading() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()], network: lan(["192.0.2.1"])))
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .inUse)

        try await running.follow(false)

        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=0 rules=0 reason=detection_off")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=cleared")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .none)
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"], "the network stays read")
        XCTAssertTrue(running.harness.pushedResolvers.isObserving)
        _ = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(running.corp.totalQueries, 0)

        try await running.follow(true)

        XCTAssertEqual(running.harness.pushedResolvers.startCount, 1, "no new store session, so no new reading")
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=1 manual_domains=0 rules=1 reason=detection_on")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=applied")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .inUse)
        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port, txID: 0x5D01)
        XCTAssertEqual(answer, corpIP)
        XCTAssertEqual(running.events("dns.network_resolver_changed").count, 1, "the network did not change")
    }

    /// Following back on with the VPN down puts nothing in use: the verdict kept while off still decides.
    @RuntimeActor func testFollowingOnAgainKeepsTheVerdictReportedWhileOff() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()])) { $0.dns.followVPNResolvers = false }
        await running.report(.connected, live: ["utun6"])
        await running.report(.disconnected(reason: .userInitiated), live: [])

        try await running.follow(true)

        XCTAssertEqual(running.host.orchestrator.detectedSplitDNSRules, [])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .idle)
        XCTAssertEqual(running.events("dns.split_detected"), [])
    }

    @RuntimeActor func testStoppingDNSStopsTheObserverAndClearsTheSet() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        await running.report(.connected, live: ["utun6"])
        XCTAssertTrue(running.harness.pushedResolvers.isObserving)

        _ = await running.host.stopDNS()
        await running.host.deliveries.drain()

        XCTAssertFalse(running.harness.pushedResolvers.isObserving)
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=0 rules=0 reason=detection_off")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=cleared")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .none)
    }

    @RuntimeActor func testEntryFilesAreWrittenForManualEntriesOnly() async throws {
        let branch = PushedResolver(serviceID: "branch", searchOrder: 2, interface: "utun6", domains: ["branch.example"], servers: ["192.0.2.53"])
        let running = try await start(
            entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.54"])],
            platform: PlatformIntegrationConfig(manageDNSResolvers: true),
            primed: PushedResolverReading(resolvers: [branch])
        )

        await running.report(.connected, live: ["utun6"])

        XCTAssertEqual(running.events("dns.split_detected"), ["interface=utun6 domains=branch.example servers=1 outcome=applied"])
        let files = try FileManager.default.contentsOfDirectory(atPath: running.harness.machine.resolverDirectory.path)
        XCTAssertEqual(files, ["corp.example"], "the detected domain writes no resolver file")
    }

    @RuntimeActor func testATunnelLeavingTheLiveSetDropsItsHeldResolvers() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp(on: "utun7")]))
        await running.report(.connected, live: ["utun3", "utun7"])
        await running.push(PushedResolverReading())
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held, "an empty reading keeps the set")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun7 domains=corp.example servers=1 outcome=held")

        await running.report(.connected, live: ["utun3"])

        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=0 rules=0 reason=vpn_connected")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun7 domains=corp.example servers=1 outcome=cleared")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.rows, [])
        _ = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(running.corp.totalQueries, 0, "the name takes the public path")
    }

    @RuntimeActor func testAReassertKeepsTheSetAndDisconnectClearsIt() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        await running.report(.connected, live: ["utun6"])

        await running.report(.reasserting, live: ["utun6"])
        await running.push(PushedResolverReading())

        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)
        XCTAssertEqual(running.events("dns.split_table_changed").count, 1, "a flap swaps nothing")
        let held = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(held, corpIP)

        await running.report(.disconnected(reason: .networkLost), live: [])
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=0 rules=0 reason=vpn_disconnected")
    }

    @RuntimeActor func testARepeatedRejectionIsReportedOnce() async throws {
        let running = try await start()
        let odd = PushedResolverRejection(serviceID: "odd", interface: "utun6", value: "bad domain", reason: .invalidDomain)
        let other = PushedResolverRejection(serviceID: "other", interface: nil, reason: .notTunnel)

        await running.push(PushedResolverReading(resolvers: [corp()], rejections: [odd]))
        await running.push(PushedResolverReading(resolvers: [corp(service: "renamed")], rejections: [odd]))
        XCTAssertEqual(running.events("dns.split_resolver_ignored"), ["service=odd interface=utun6 reason=invalid_domain"])

        await running.push(PushedResolverReading(resolvers: [corp()], rejections: [odd, other]))
        XCTAssertEqual(running.events("dns.split_resolver_ignored").last, "service=other interface=none reason=not_tunnel")
        XCTAssertEqual(running.events("dns.split_resolver_ignored").count, 2)
    }

    @RuntimeActor func testAStoreFailureIsReportedOncePerStart() async throws {
        let running = try await start(primed: PushedResolverReading(failure: .storeSubscribe))
        await running.push(PushedResolverReading(failure: .storeSubscribe))
        await running.push(PushedResolverReading(rejections: [], failure: .storeSubscribe))

        XCTAssertEqual(running.events("dns.split_detection_failed"), ["reason=store_subscribe attempt=1"])
        XCTAssertEqual(running.events("dns.split_table_changed"), [], "the host runs on manual entries alone")
    }

    @RuntimeActor func testEachReportedRetryIsAnEventAndTheGoodReadingAfterThemIsARecovery() async throws {
        let running = try await start(primed: PushedResolverReading(failure: .storeCreate))
        await running.report(.connected, live: ["utun6"])
        await running.push(PushedResolverReading(failure: .storeSubscribe, failedAttempts: 2))
        await running.push(PushedResolverReading(resolvers: [corp()], failedAttempts: 2))
        await running.push(PushedResolverReading(resolvers: [corp()]))

        XCTAssertEqual(running.events("dns.split_detection_failed"), [
            "reason=store_create attempt=1", "reason=store_subscribe attempt=2",
        ])
        XCTAssertEqual(running.events("dns.split_detection_recovered"), ["attempts=2"], "once, on the reading that ended the run")
        XCTAssertEqual(running.events("dns.split_detected"), ["interface=utun6 domains=corp.example servers=1 outcome=applied"])
    }

    // MARK: - Readings that outrun the owner

    /// The fake delivers on the calling thread, which here is the owner's, so no delivery runs between the two.
    @RuntimeActor func testAWithdrawalThatArrivesBeforeTheOwnerTookTheResolverStillHoldsIt() async throws {
        let running = try await start()
        await running.report(.connected, live: ["utun6"])

        running.harness.pushedResolvers.emit(PushedResolverReading(resolvers: [corp()]))
        running.harness.pushedResolvers.emit(PushedResolverReading())
        await running.host.deliveries.drain()

        let row = DetectedSplitDNSDisplay.Row(interface: "utun6", domains: ["corp.example"], servers: ["192.0.2.53"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .init(state: .held, rows: [row]))
        XCTAssertEqual(running.events("dns.split_table_changed"), ["detected_domains=1 manual_domains=0 rules=1 reason=pushed"])
        XCTAssertEqual(
            running.events("dns.split_detected"), ["interface=utun6 domains=corp.example servers=1 outcome=held"],
            "the set that was in use for no owner turn is not reported"
        )
        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(answer, corpIP)
    }

    @RuntimeActor func testABurstOfReadingsQueuesOneDeliveryToTheOwner() async throws {
        let running = try await start()
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.deliveries.inFlightCount, 0)

        for index in 0..<200 {
            running.harness.pushedResolvers.emit(PushedResolverReading(resolvers: [corp(service: "service-\(index)")]))
        }

        XCTAssertEqual(running.host.deliveries.inFlightCount, 1)
        await running.host.deliveries.drain()
        XCTAssertEqual(running.events("dns.split_table_changed").count, 1)
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .inUse)
    }

    // MARK: - A store that cannot be read

    @RuntimeActor func testAStoreReadFailureLeavesTheManualEntriesAloneUntilTheStoreReadsAgain() async throws {
        let running = try await start(
            entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.54"])],
            primed: PushedResolverReading(resolvers: [corp()])
        )
        await running.report(.connected, live: ["utun6"])
        await running.push(PushedResolverReading())
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)

        await running.push(PushedResolverReading(failure: .storeRead))

        XCTAssertEqual(running.events("dns.split_detection_failed"), ["reason=store_read attempt=1"])
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=0 manual_domains=1 rules=1 reason=detection_failed")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=cleared")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .init(state: .inUse, rows: []))
        let failed = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(failed, manualIP)
        XCTAssertEqual(running.corp.totalQueries, 0, "the tunnel's server is not asked on a set nothing vouches for")

        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.rows, [], "a VPN report brings nothing back")

        await running.push(PushedResolverReading(resolvers: [corp()]))

        XCTAssertEqual(running.events("dns.split_detection_failed").count, 1)
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=1 manual_domains=1 rules=1 reason=pushed")
        XCTAssertEqual(running.events("dns.split_detected").last, "interface=utun6 domains=corp.example servers=1 outcome=applied")
        let restored = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(restored, corpIP)
    }

    // MARK: - Lifecycle

    /// The forwarder restarts for a DNS edit and passes through `stopped` on the way. Detection must not follow it
    /// down: stopping drops the held set, and the tunnel's withdrawn key would not bring it back.
    @RuntimeActor func testAForwarderRestartForADNSEditKeepsDetectionRunningAndTheHeldSet() async throws {
        let running = try await start(
            entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.54"])],
            primed: PushedResolverReading(resolvers: [corp()])
        )
        await running.report(.connected, live: ["utun6"])
        await running.push(PushedResolverReading())
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)

        var edited = try ProxyConfigPersistence.load(in: running.harness.environment, allowMissing: false)
        edited.dnsEntries.append(DomainDNSEntry(domain: "branch.example", servers: ["192.0.2.54"]))
        try ProxyConfigPersistence.save(edited, in: running.harness.environment)
        await running.host.reloadConfiguration()
        await running.host.deliveries.drain()

        XCTAssertEqual(running.events("config.dns_restart").count, 1, "the edit restarted the forwarder")
        XCTAssertEqual(running.host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertTrue(running.harness.pushedResolvers.isObserving)
        XCTAssertEqual(running.harness.pushedResolvers.startCount, 1, "the observer was not stopped and started again")
        XCTAssertFalse(running.events("dns.split_table_changed").contains { $0.hasSuffix("reason=detection_off") })
        XCTAssertEqual(running.events("dns.split_table_changed").last, "detected_domains=1 manual_domains=2 rules=2 reason=config")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)
        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(answer, corpIP)
    }

    /// The restart above cannot tell the admission from the run state: the orchestrator publishes `stopped` and
    /// `starting` with no suspension between them, so the host's delivery reads `starting` whatever a bind or a
    /// delay holds. This publishes `stopped` by itself, under the admitted start, and gives the owner its turn.
    @RuntimeActor func testAStoppedRunStateUnderAnAdmittedStartKeepsDetectionRunningAndTheHeldSet() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        await running.report(.connected, live: ["utun6"])
        await running.push(PushedResolverReading())
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)
        XCTAssertTrue(running.host.orchestrator.dnsForwarderAdmitted)

        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsRunState = .stopped }
        await running.host.deliveries.drain()

        XCTAssertTrue(running.harness.pushedResolvers.isObserving)
        XCTAssertEqual(running.events("dns.split_table_changed"), ["detected_domains=1 manual_domains=0 rules=1 reason=vpn_connected"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)

        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsRunState = .starting }
        await running.host.deliveries.drain()
        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsRunState = .running }
        await running.host.deliveries.drain()

        XCTAssertEqual(running.harness.pushedResolvers.startCount, 1, "the observer was not stopped and started again")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .held)
        let answer = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(answer, corpIP)
    }

    /// A failed start stops detection on the delivery of its snapshot. The failed reading lands after that delivery
    /// was queued and before the owner runs it, so the stop is the first to take it.
    @RuntimeActor func testAStoreFailureThatArrivesJustBeforeDetectionStopsIsStillReported() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        await running.report(.connected, live: ["utun6"])

        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsRunState = .failed }
        running.harness.pushedResolvers.emit(PushedResolverReading(failure: .storeRead))
        await running.host.deliveries.drain()

        XCTAssertFalse(running.harness.pushedResolvers.isObserving)
        let reported = running.host.orchestrator.eventLog.events.suffix(3).map { "\($0.event) \($0.detail ?? "")" }
        XCTAssertEqual(reported, [
            "dns.split_detection_failed reason=store_read attempt=1",
            "dns.split_detected interface=utun6 domains=corp.example servers=1 outcome=cleared",
            "dns.split_table_changed detected_domains=0 manual_domains=0 rules=0 reason=detection_off",
        ])
    }

    /// The VPN monitor's new session reports its first reading after the next Start brought detection up, and the pushed-resolver
    /// observer reads the store first. Until that report the verdict is the cold start's `.unknown`, which withholds the set
    /// (decision 0048): the connected verdict from before the stop would put a tunnel's resolvers in use that may be gone.
    @RuntimeActor func testARestartWithholdsTheReadingUntilTheNewMonitorSessionReports() async throws {
        let running = try await start(primed: PushedResolverReading(resolvers: [corp()]))
        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .inUse)
        let reported = running.events("dns.split_detected")

        await running.host.stopRuntime()
        await running.host.deliveries.drain()
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS, .none)
        XCTAssertEqual(
            running.events("dns.split_table_changed").suffix(1), ["detected_domains=0 manual_domains=0 rules=0 reason=detection_off"],
            "the forwarder's stop withdrew the set before the monitor stopped"
        )
        try await running.host.startRuntime()
        await running.host.deliveries.drain()

        XCTAssertEqual(running.harness.pushedResolvers.startCount, 2, "the observer read the store again")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .idle, "the reading waits for the new session's report")
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.rows.count, 1)
        XCTAssertEqual(running.events("dns.split_detected").count, reported.count + 1, "only the stop's clear since")
        let asked = running.corp.totalQueries
        _ = try await SplitDNSProbe.resolve("host.corp.example", port: running.port)
        XCTAssertEqual(running.corp.totalQueries, asked, "no query went to the tunnel's server")

        await running.report(.connected, live: ["utun6"])
        XCTAssertEqual(running.host.orchestrator.snapshot.detectedSplitDNS.state, .inUse, "the new session's report puts it in use")
    }

    private func lan(_ servers: [String], skipped: Int = 0) -> NetworkResolver {
        NetworkResolver(serviceID: "wifi", interface: "en0", servers: servers, skipped: skipped)
    }

    @RuntimeActor func testTheNetworkServersReachTheForwarderWhateverTheVPNVerdict() async throws {
        let running = try await start()
        await running.report(.disconnected(reason: .userInitiated), live: [])

        await running.push(PushedResolverReading(network: lan(["192.0.2.1"], skipped: 1)))

        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"], "off the VPN, the gate withholds nothing here")
        XCTAssertEqual(running.events("dns.network_resolver_changed"), ["interface=en0 servers=1 domains=0 skipped=1"], "counts, never addresses")
        XCTAssertEqual(running.events("dns.split_table_changed"), [], "the split-DNS table is not touched")

        await running.push(PushedResolverReading(network: lan(["192.0.2.1"], skipped: 1)))
        XCTAssertEqual(running.events("dns.network_resolver_changed").count, 1, "an unchanged set is not reported again")

        await running.push(PushedResolverReading(failure: .storeRead))
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, [], "a failed reading vouches for nothing")
        XCTAssertEqual(running.events("dns.network_resolver_changed").last, "interface=none servers=0 domains=0 skipped=0")
    }

    @RuntimeActor func testStoppingDetectionClearsTheNetworkServers() async throws {
        let running = try await start(primed: PushedResolverReading(network: lan(["192.0.2.1"])))
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"])

        _ = await running.host.stopDNS()
        await running.host.deliveries.drain()

        XCTAssertEqual(running.host.orchestrator.networkResolverServers, [])
    }

    @RuntimeActor func testWithFollowingOffEachNetworkChangeAndStoreFailureIsReportedInNetworkTerms() async throws {
        let running = try await start { $0.dns.followVPNResolvers = false }
        await running.report(.disconnected(reason: .userInitiated), live: [])

        await running.push(PushedResolverReading(network: lan(["192.0.2.1"])))
        await running.push(PushedResolverReading(resolvers: [corp()], network: lan(["192.0.2.1"])))
        XCTAssertEqual(running.events("dns.network_resolver_changed"), ["interface=en0 servers=1 domains=0 skipped=0"])

        await running.push(PushedResolverReading(network: NetworkResolver(
            serviceID: "wifi", interface: "en0", servers: ["192.0.2.1"], domains: ["corp.example"]
        )))
        XCTAssertEqual(running.events("dns.network_resolver_changed").last, "interface=en0 servers=1 domains=1 skipped=0")
        XCTAssertEqual(running.host.orchestrator.networkTrust.network.domains, ["corp.example"], "a domain-only change counts")

        await running.push(PushedResolverReading(network: lan(["192.0.2.1", "192.0.2.2"])))
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1", "192.0.2.2"])

        await running.push(PushedResolverReading(failure: .storeRead))
        XCTAssertEqual(running.events("dns.network_reading_failed"), ["reason=store_read attempt=1"])
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, [], "a failed reading vouches for nothing")

        await running.push(PushedResolverReading(failedAttempts: 1, network: lan(["192.0.2.1"])))
        XCTAssertEqual(running.events("dns.network_reading_recovered"), ["attempts=1"])
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"])
        for name in ["dns.split_detection_failed", "dns.split_detection_recovered", "dns.split_table_changed", "dns.split_detected"] {
            XCTAssertEqual(running.events(name), [], name)
        }
    }

    @RuntimeActor func testWithFollowingOffAStopClearsTheNetworkAndTheNextStartReadsItAgain() async throws {
        let running = try await start(primed: PushedResolverReading(network: lan(["192.0.2.1"]))) {
            $0.dns.followVPNResolvers = false
        }
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"])

        _ = await running.host.stopDNS()
        await running.host.deliveries.drain()
        XCTAssertFalse(running.harness.pushedResolvers.isObserving)
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, [])

        _ = try await running.host.startDNS()
        await running.host.deliveries.drain()
        XCTAssertEqual(running.harness.pushedResolvers.startCount, 2)
        XCTAssertEqual(running.host.orchestrator.networkResolverServers, ["192.0.2.1"])
    }

    /// The reading is received and its delivery queued, then the stop runs in the same owner turn, so the delivery
    /// runs after the stop and has no network to apply.
    @RuntimeActor func testAReadingQueuedBehindAStopDoesNotPutTheNetworkBack() async throws {
        let running = try await start(primed: PushedResolverReading(network: lan(["192.0.2.1"]))) {
            $0.dns.followVPNResolvers = false
        }

        running.harness.pushedResolvers.emit(PushedResolverReading(network: lan(["192.0.2.2"])))
        XCTAssertEqual(running.host.deliveries.inFlightCount, 1, "the reading's delivery waits for the owner")
        running.host.orchestrator.mutateSnapshotForTesting { $0.dnsRunState = .failed }
        running.host.reconcileSplitDNSDetection()
        XCTAssertFalse(running.harness.pushedResolvers.isObserving)
        await running.host.deliveries.drain()

        XCTAssertEqual(running.host.orchestrator.networkResolverServers, [])
        XCTAssertEqual(running.events("dns.network_resolver_changed"), [
            "interface=en0 servers=1 domains=0 skipped=0", "interface=none servers=0 domains=0 skipped=0",
        ], "the reading taken before the stop was never applied")
    }

    // MARK: - Trusted networks (decision 0058)

    @RuntimeActor func testAProfilesEntryMatchesTheNetworkAndIsReportedWithCounts() async throws {
        let running = try await start()
        running.harness.managedPreferences.set([
            ManagedTrustedNetworksReader.trustedNetworksKey: [
                ["Name": "Corp", "DNSServers": ["10.0.0.53"], "Domains": ["Corp.Example."]],
                ["Name": "Broken", "DNSServers": ["127.0.0.1"]],
            ],
        ])
        await running.report(.disconnected(reason: .userInitiated), live: [])

        await running.push(PushedResolverReading(network: NetworkResolver(
            serviceID: "wifi", interface: "en0", servers: ["10.0.0.53"], domains: ["corp.example"]
        )))

        XCTAssertEqual(running.events("config.managed_trusted_networks"), ["count=1 dropped=1 user_entries=allowed"])
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.network.name, "Corp")
        XCTAssertEqual(running.host.orchestrator.networkTrust.match?.source, .managed)
        XCTAssertEqual(running.events("dns.trusted_network_changed"), ["network=Corp source=managed servers=1 domains=1"])

        running.harness.managedPreferences.set([ManagedTrustedNetworksReader.allowUserTrustedNetworksKey: false])
        await running.push(PushedResolverReading(network: NetworkResolver(
            serviceID: "wifi", interface: "en0", servers: ["10.0.0.53"], domains: []
        )))
        XCTAssertEqual(running.events("config.managed_trusted_networks").last, "count=0 dropped=0 user_entries=ignored")
        XCTAssertNil(running.host.orchestrator.networkTrust.match)
    }
}
