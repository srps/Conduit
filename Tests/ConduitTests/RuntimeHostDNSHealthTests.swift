// SPDX-License-Identifier: Apache-2.0
import XCTest
import ConduitShared
@testable import ConduitControl
@testable import ConduitRuntime
@testable import PlatformMac
@testable import ProxyKernel

/// The host's one DNS health observation through the actual service and framed client, over a `FakeMachine` and a scratch root. The
/// harness's injected probe answers nothing, so a relay restart's own final probe finds the pipeline unresponsive. A reading is reported
/// through the host's existing internal entry, with the token its timer would have armed; a held restart parks on its final probe.
final class RuntimeHostDNSHealthTests: XCTestCase {
    private var harness: InteractiveHostHarness?

    override func tearDown() async throws {
        await harness?.tearDown()
        harness = nil
        try await super.tearDown()
    }

    private let proxyAndDNS = PlatformIntegrationConfig(manageSystemProxy: true, manageEnvironmentVariables: true, manageSystemDNS: true)

    private struct Composed {
        let host: RuntimeHost
        let harness: InteractiveHostHarness
        let composition: RuntimeControlComposition
        let client: any RuntimeClient
    }

    /// A running host with DNS managed, its health timer armed, and the framed client over its service.
    @RuntimeActor private func composeRunning() async throws -> Composed {
        let harness = try makeInteractiveHarness(platform: proxyAndDNS, dnsForwarderEnabled: true)
        self.harness = harness
        let host = try await harness.makeHost()
        let composition = RuntimeControlComposition(
            host: host, limits: try RuntimeServiceFixtures.hostLimits(), timing: .system, scheduling: TaskOwnerScheduling()
        )
        let client = try makeFramedRuntimeClient(
            transport: composition.transport, limits: ControlFrameLimits(maxFrameBytes: 64 * 1024), wireBudgetCap: .seconds(30)
        )
        try await host.startRuntime()
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertNotNil(host.dnsHealthTimer, "the timer runs beside the managed DNS")
        return Composed(host: host, harness: harness, composition: composition, client: client)
    }

    @RuntimeActor private func deadline() -> RuntimeDeadline {
        .after(.seconds(30), from: ContinuousClock.now)
    }

    /// A failure bound on real effects: polls an observed boundary, never decides by time.
    @RuntimeActor private func eventually(_ condition: @RuntimeActor () -> Bool) async throws -> Bool {
        for _ in 0..<2_000 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// A failed reading restarts the relay; its own final probe finds the pipeline unresponsive, so the host's snapshot carries the fixed
    /// DNS error while the kernel still reports the forwarder running. A subscriber is told without asking, and a later read after the gap
    /// reads the same. An error of the kernel's own wins. An alive reading for the same run clears it, at a newer presentation revision.
    @RuntimeActor func testAnUnresponsiveRestartDegradesTheSnapshotAndAnAliveReadingRecoversIt() async throws {
        let composed = try await composeRunning()
        let host = composed.host
        let stream = try await composed.client.subscribe(.live, deadline: deadline())
        defer { stream.cancel() }
        _ = try await stream.next(deadline())
        let before = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertNil(before.dnsError)

        let token = host.lanes.dns.observationToken
        host.handleDNSHealthResult(alive: false, armedBy: token)
        await host.deliveries.drain()
        XCTAssertTrue(host.dnsRelayUnresponsive)
        XCTAssertTrue(host.orchestrator.eventLog.events.contains {
            $0.event == "dns.pipeline_unresponsive" && $0.detail == "source=health_timer"
        }, "the restart's result is recorded under a host-neutral source")

        var pushed: ControlRuntimeSnapshot?
        for _ in 0..<32 where pushed == nil {
            if case .snapshot(let snapshot) = try await stream.next(deadline()), snapshot.dnsError != nil { pushed = snapshot }
        }
        XCTAssertEqual(pushed?.dnsError, RuntimeHost.dnsRelayUnresponsiveError, "the owner's change reached the subscriber")

        let degraded = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertEqual(degraded.dnsRunState, .running, "the kernel's run state stays authoritative")
        XCTAssertEqual(degraded.dnsError, RuntimeHost.dnsRelayUnresponsiveError)
        XCTAssertGreaterThan(degraded.stamp.presentationRevision, before.stamp.presentationRevision)

        host.orchestrator.mutateSnapshotForTesting { $0.dnsError = "Forwarder reported its own error" }
        let kernelError = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertEqual(kernelError.dnsError, "Forwarder reported its own error", "the kernel's own error wins")
        host.orchestrator.mutateSnapshotForTesting { $0.dnsError = nil }

        host.handleDNSHealthResult(alive: true, armedBy: token)
        XCTAssertFalse(host.dnsRelayUnresponsive)
        let recovered = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertNil(recovered.dnsError)
        XCTAssertEqual(recovered.dnsRunState, .running)
        XCTAssertGreaterThan(recovered.stamp.presentationRevision, degraded.stamp.presentationRevision)
    }

    /// A launch that declined system DNS recovery keeps the decline while DNS runs on a relay that failed to start. The health timer's
    /// alive reading for this run is the relay answering, so it clears the decline, as a written system DNS would.
    @RuntimeActor func testAnAliveReadingClearsADeclinedSystemDNSRecovery() async throws {
        let harness = try makeInteractiveHarness(platform: proxyAndDNS, dnsForwarderEnabled: true)
        self.harness = harness
        let journal = PlatformStateJournal(fileURL: harness.environment.platformStateFile)
        journal.recordPrior(surface: .systemDNS, scope: "Wi-Fi", value: ["servers": "192.0.2.1"])
        journal.markApplied(surface: .systemDNS)
        harness.machine.describe("Wi-Fi") { $0.dnsServers = ["127.0.0.1"] }
        harness.dnsProbe = FakeDNSProbe(timingOut: [53])
        let host = try await harness.makeHost()
        XCTAssertTrue(host.systemDNSRecoveryDeclined, "the timed-out probe declined the restore")

        harness.machine.privilege.failing = [.startDNSRelay]
        try await host.startRuntime()
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        XCTAssertTrue(host.systemDNSRecoveryDeclined, "a relay that did not start leaves the machine as the decline found it")
        harness.machine.privilege.failing = []

        host.handleDNSHealthResult(alive: true, armedBy: host.lanes.dns.observationToken)
        XCTAssertFalse(host.systemDNSRecoveryDeclined, "the relay answers this run")
    }

    /// A relay restart that a Stop superseded while its final probe was out says nothing about the machine the Stop left: a Stop that
    /// could not put the recorded servers back keeps the decline.
    @RuntimeActor func testASupersededRelayRestartKeepsADeclinedSystemDNSRecovery() async throws {
        let harness = try makeInteractiveHarness(platform: proxyAndDNS, dnsForwarderEnabled: true)
        self.harness = harness
        let journal = PlatformStateJournal(fileURL: harness.environment.platformStateFile)
        journal.recordPrior(surface: .systemDNS, scope: "Wi-Fi", value: ["servers": "192.0.2.1"])
        journal.markApplied(surface: .systemDNS)
        harness.machine.describe("Wi-Fi") { $0.dnsServers = ["127.0.0.1"] }
        harness.dnsProbe = FakeDNSProbe(timingOut: [53])
        let host = try await harness.makeHost()
        XCTAssertTrue(host.systemDNSRecoveryDeclined)

        harness.machine.privilege.failing = [.startDNSRelay]
        try await host.startRuntime()
        harness.machine.privilege.failing = []
        XCTAssertTrue(host.systemDNSRecoveryDeclined)

        harness.dnsProbe.setAnswering([53])
        let run = host.lanes.dns.observationToken
        harness.hold.arm(onQueueLabeled: ".platform-work") { name, values in name == "dns-probe" && values == ["53"] }
        host.handleDNSHealthResult(alive: false, armedBy: run)
        await harness.hold.waitUntilReached()
        harness.machine.privilege.failing = [.setDNSServers]
        let stop = Task { await host.stopRuntime() }
        let superseded = try await eventually { run.isSuperseded }
        XCTAssertTrue(superseded, "the Stop began while the restart was out")
        harness.hold.release()
        await stop.value
        await host.deliveries.drain()
        harness.machine.privilege.failing = []
        XCTAssertTrue(host.orchestrator.eventLog.events.contains { $0.event == "dns.relay_restarted" }, "the restart's result is reported")
        XCTAssertTrue(host.systemDNSRecoveryDeclined, "the Stop could not restore, so system DNS still points at a relay nobody runs")
    }

    /// Readings belong to the run whose timer armed them. A restart for run A whose final probe is held while a Stop begins reports its
    /// result, but sets no observation: the Stop superseded A. In run B, A's late failed reading restarts nothing and its late alive
    /// reading clears nothing; B's own failed reading is B's observation, and B's Stop clears it with its timer.
    @RuntimeActor func testAReadingOrRestartOfASupersededRunNeverBecomesTheNewerRunsObservation() async throws {
        let composed = try await composeRunning()
        let host = composed.host
        let harness = composed.harness
        let runA = host.lanes.dns.observationToken

        // The restart's own final probe asks port 53 on the platform queue, where it parks.
        harness.hold.arm(onQueueLabeled: ".platform-work") { name, values in name == "dns-probe" && values == ["53"] }
        host.handleDNSHealthResult(alive: false, armedBy: runA)
        await harness.hold.waitUntilReached()
        let stop = Task { await host.stopRuntime() }
        let superseded = try await eventually { runA.isSuperseded }
        XCTAssertTrue(superseded, "the Stop began while A's restart was out")
        harness.hold.release()
        await stop.value
        await host.deliveries.drain()
        XCTAssertFalse(host.dnsRelayUnresponsive, "A's late restart result is not an observation of anything running")

        try await host.startRuntime()
        let runB = host.lanes.dns.observationToken
        XCTAssertFalse(runB.isSuperseded)
        let relayStarts = harness.machine.privilege.commands(matching: .startDNSRelay).count
        host.handleDNSHealthResult(alive: false, armedBy: runA)
        await host.deliveries.drain()
        XCTAssertEqual(harness.machine.privilege.commands(matching: .startDNSRelay).count, relayStarts, "no restart for a superseded run")
        XCTAssertFalse(host.dnsRelayUnresponsive)
        let afterStaleReading = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertNil(afterStaleReading.dnsError)

        host.handleDNSHealthResult(alive: false, armedBy: runB)
        await host.deliveries.drain()
        XCTAssertTrue(host.dnsRelayUnresponsive, "B's own reading is B's observation")
        host.handleDNSHealthResult(alive: true, armedBy: runA)
        XCTAssertTrue(host.dnsRelayUnresponsive, "A's late alive reading clears nothing of B's")
        let degradedB = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertEqual(degradedB.dnsError, RuntimeHost.dnsRelayUnresponsiveError)

        await host.stopRuntime()
        XCTAssertFalse(host.dnsRelayUnresponsive, "the Stop ends the observation with its timer")
        let stopped = try await composed.client.readSnapshot(deadline: deadline())
        XCTAssertNil(stopped.dnsError)
        XCTAssertNotEqual(stopped.dnsRunState, .running)
    }

    /// A host whose health timer probes every few milliseconds, its probe answering until the test says otherwise. The config on disk
    /// is edited before the host opens.
    @RuntimeActor private func makeProbingHost(
        editing edit: (inout ProxyConfig) -> Void = { _ in }
    ) async throws -> (RuntimeHost, InteractiveHostHarness) {
        let harness = try makeInteractiveHarness(platform: proxyAndDNS, dnsForwarderEnabled: true)
        self.harness = harness
        var config = try ProxyConfigPersistence.load(in: harness.environment, allowMissing: false)
        edit(&config)
        try ProxyConfigPersistence.save(config, in: harness.environment)
        harness.dnsHealthProbeInterval = .milliseconds(20)
        harness.dnsProbe.setAnswering([53])
        return (try await harness.makeHost(), harness)
    }

    /// The timer's own readings act for the run that holds DNS now: once the probe stops answering, a reading restarts the relay and its
    /// final probe degrades the snapshot; once it answers again, a reading clears it.
    @RuntimeActor private func assertTheTimersReadingsAct(
        _ host: RuntimeHost, _ harness: InteractiveHostHarness, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let relayStarts = harness.machine.privilege.commands(matching: .startDNSRelay).count
        harness.dnsProbe.setAnswering([])
        let restarted = try await eventually {
            harness.machine.privilege.commands(matching: .startDNSRelay).count > relayStarts && host.dnsRelayUnresponsive
        }
        XCTAssertTrue(restarted, "a failed reading restarts the relay", file: file, line: line)
        harness.dnsProbe.setAnswering([53])
        let recovered = try await eventually { !host.dnsRelayUnresponsive }
        XCTAssertTrue(recovered, "an alive reading clears the observation", file: file, line: line)
    }

    /// An explicit DNS Start over the running forwarder takes its run over: the timer reads for the Start, not for the run it replaced.
    @RuntimeActor func testADNSStartOverTheRunningForwarderKeepsTheTimersReadings() async throws {
        let (host, harness) = try await makeProbingHost()
        try await host.startRuntime()
        let outcome = try await host.startDNS()
        XCTAssertEqual(outcome.modules.dns, .started)
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running)
        await host.deliveries.drain()
        try await assertTheTimersReadingsAct(host, harness)
        await host.stopRuntime()
    }

    /// A Start of the proxy and DNS whose proxy cannot bind leaves the running forwarder as it was, and its timer keeps reading for it.
    @RuntimeActor func testAStartWhoseProxyFailsBesideTheRunningForwarderKeepsTheTimersReadings() async throws {
        let occupied = try HeldTCPListener()
        let (host, harness) = try await makeProbingHost { $0.localPort = occupied.port }
        _ = try await host.startDNS()
        XCTAssertFalse(host.runtimeState().proxyIsUp)
        do {
            try await host.startRuntime()
            XCTFail("the proxy cannot bind its port")
        } catch {}
        XCTAssertEqual(host.orchestrator.snapshot.dnsRunState, .running, "the failed Start leaves DNS running")
        await host.deliveries.drain()
        try await assertTheTimersReadingsAct(host, harness)
        await host.stopRuntime()
    }

    @RuntimeActor private func relayTarget(_ harness: InteractiveHostHarness) -> Int? {
        harness.machine.privilege.commands(matching: .startDNSRelay).last?.first.flatMap { Int($0) }
    }

    /// Port 0 makes every rebind take another port, as an edited port does.
    @RuntimeActor private func rebindForwarder(_ host: RuntimeHost, _ harness: InteractiveHostHarness) async throws {
        var config = try ProxyConfigPersistence.load(in: harness.environment, allowMissing: false)
        config.dohProviders = ["http://127.0.0.1:9/changed"]
        try ProxyConfigPersistence.save(config, in: harness.environment)
        guard case .adopted = await host.reloadConfiguration() else { return XCTFail("the reload was not adopted") }
    }

    /// The relay follows the forwarder to the port a DNS edit's rebind left it on, and the health timer restarts it there (#451).
    @RuntimeActor func testTheRelayFollowsTheForwarderToANewPort() async throws {
        let (host, harness) = try await makeProbingHost { $0.dnsForwarderPort = 0 }
        try await host.startRuntime()
        let first = try XCTUnwrap(host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertEqual(relayTarget(harness), first)

        try await rebindForwarder(host, harness)
        let second = try XCTUnwrap(host.orchestrator.snapshot.bindings.dnsPort)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(relayTarget(harness), second)
        XCTAssertEqual(
            host.orchestrator.eventLog.events.last { $0.event == "dns.relay_retargeted" }?.detail,
            "port=\(second) reason=forwarder_rebound"
        )

        try await assertTheTimersReadingsAct(host, harness)
        XCTAssertEqual(relayTarget(harness), second, "the timer restarts the relay at the bound port")
        await host.stopRuntime()
    }

    /// A move the helper refuses is reported, and the timer's next failed reading makes it.
    @RuntimeActor func testARefusedRelayMoveIsRetriedByTheHealthTimer() async throws {
        let (host, harness) = try await makeProbingHost { $0.dnsForwarderPort = 0 }
        try await host.startRuntime()
        harness.machine.privilege.failing = [.startDNSRelay]
        try await rebindForwarder(host, harness)
        harness.machine.privilege.failing = []
        let second = try XCTUnwrap(host.orchestrator.snapshot.bindings.dnsPort)

        harness.dnsProbe.setAnswering([])
        let starts = harness.machine.privilege.commands(matching: .startDNSRelay).count
        let moved = try await eventually {
            harness.machine.privilege.commands(matching: .startDNSRelay).count > starts && self.relayTarget(harness) == second
        }
        XCTAssertTrue(moved)
        await host.stopRuntime()
    }
}
