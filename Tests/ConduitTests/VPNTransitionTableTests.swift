// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
import ConduitShared
import ProxyControlBridge
@testable import ProxyAuth
@testable import ProxyKernel

/// Phase 4 transition table tests for `ProxyOrchestrator.handleVPNStateChange(_:)`.
/// Drives the orchestrator with synthetic `VPNObservedState` events and asserts
/// on snapshot transitions, emitted RuntimeEvents, and downstream side effects
/// (breaker reset, reprobe cadence, log severity).
///
/// Tests run with an isolated orchestrator (no real upstream proxies, no
/// SCDynamicStore, no live system side effects) per AGENTS.md "Never let
/// pm-proxy touch the host." We start the proxy with empty upstreams so it
/// boots into direct mode immediately, then exercise the transition table.
final class VPNTransitionTableTests: XCTestCase {

    // MARK: - Helpers

    @RuntimeActor private func makeOrchestrator() -> ProxyOrchestrator {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0  // ephemeral port; no port-conflict flakiness
        config.upstreams = [] // start in direct mode
        return ProxyOrchestrator(config: config, logger: DiscardingLogSink())
    }

    /// Find an event whose `event` string equals `name` and was emitted after
    /// `since`. Returns nil if none. Filtering by timestamp guards against
    /// startup events (proxy.starting, etc.) leaking into assertions.
    @RuntimeActor private func event(named name: String, in log: RuntimeEventLog, since: Date) -> RuntimeEvent? {
        log.events.last { $0.event == name && $0.timestamp >= since }
    }

    /// The production control projection the status path uses; it refuses a negative flap duration.
    private func projectToControl(_ snapshot: ProxyOrchestratorSnapshot) throws -> ControlRuntimeSnapshot {
        try RuntimeSnapshotControlProjection.snapshot(
            snapshot,
            stamp: ControlRuntimeStamp(
                incarnation: ControlHostIncarnation(rawValue: UUID()),
                presentationRevision: try XCTUnwrap(ControlPresentationRevision(rawValue: 1)),
                configRevision: try XCTUnwrap(ControlConfigRevision(rawValue: 1)),
                lifecycleRevision: try XCTUnwrap(ControlLifecycleRevision(rawValue: 1))
            ),
            profileName: "Default",
            collectionRevisions: ControlCollectionRevisions()
        )
    }

    /// An upstream that answers every request with a Negotiate 407, which the probe counts as a reachable proxy.
    private static func bindNegotiateChallengingUpstream() async throws -> Channel {
        try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(StaticRawHTTPResponseHandler(
                    response:
                        "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                        "Proxy-Authenticate: Negotiate\r\n" +
                        "Content-Length: 0\r\n" +
                        "\r\n"
                ))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    @RuntimeActor private func vpnEvents(in log: RuntimeEventLog, since: Date) -> [RuntimeEvent] {
        log.events.filter { $0.kind == .vpn && $0.timestamp >= since }
    }

    // MARK: - .reasserting transition

    @RuntimeActor func testReassertingSetsTransientCauseAndEmitsFlapStart() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        // Prime: VPN was connected. (orchestrator booted in .unknown; we
        // need to walk through .connected first so .reasserting has something
        // to recover from.)
        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        // Now flap.
        await orchestrator.handleVPNStateChange(.reasserting)

        XCTAssertEqual(orchestrator.snapshot.vpnState, .reasserting)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .transientNetworkChange,
                       ".reasserting must yield .transientNetworkChange (silent grace state)")
        XCTAssertNotNil(event(named: "vpn.flap.start", in: orchestrator.eventLog, since: cutoff),
                        "Reasserting transition must emit vpn.flap.start")
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.lastHealthSummary,
                       DirectModeCause.transientNetworkChange.healthSummary)
    }

    // MARK: - Routing transition signal (#97)

    /// Every VPN transition, and every direct-mode change, stamps the signal
    /// the strict-mode hint reads; an interface-only change does not.
    @RuntimeActor func testVPNTransitionsStampTheRoutingTransitionSignal() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }
        let signal = orchestrator.routingTransitions

        var last = signal.current.completed
        for state: VPNObservedState in [.connected, .reasserting, .connected, .disconnected(reason: .userInitiated), .connected] {
            await orchestrator.handleVPNStateChange(state, interfaceName: "utun4")
            XCTAssertGreaterThan(signal.current.completed, last, "\(state) did not stamp the signal")
            XCTAssertEqual(signal.current.inFlight, 0, "\(state) left a transition open")
            XCTAssertTrue(signal.isSettling(at: Date(), window: DirectConnectDetector.strictHintSettleWindow))
            last = signal.current.completed
        }

        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun5")
        XCTAssertEqual(signal.current.completed, last, "an interface-only change is not a transition")

        orchestrator.setDirectModeForTesting(.upstreamsUnreachable)
        XCTAssertEqual(signal.current.completed, last + 1, "a direct-mode change did not stamp the signal")
        orchestrator.setDirectModeForTesting(.none)
        XCTAssertEqual(signal.current.completed, last + 2, "upstreams recovering did not stamp the signal")
        orchestrator.setDirectModeForTesting(.none)
        XCTAssertEqual(signal.current.completed, last + 2, "an unchanged cause is not a transition")
    }

    /// A handler reads the direct-mode cause, then the signal. It must never
    /// see a new cause while the signal still says settled: the signal is
    /// stamped before the cause is published, entering or leaving (#97).
    @RuntimeActor func testDirectModeChangeStampsTheSignalBeforePublishingTheCause() async {
        let box = NIOLockedValueBox(ProxyOrchestrator.PublishedRouting(cause: .upstreamsUnreachable))
        let seenAtStamp = NIOLockedValueBox<[DirectModeCause]>([])
        let signal = RoutingTransitionSignal(now: {
            seenAtStamp.withLockedValue { $0.append(box.withLockedValue { $0.cause }) }
            return Date()
        })
        XCTAssertEqual(ProxyOrchestrator.publishDirectMode(.none, to: box, stamping: signal).cause, .upstreamsUnreachable)
        XCTAssertEqual(ProxyOrchestrator.publishDirectMode(.vpnDisconnected, to: box, stamping: signal).cause, .none)
        XCTAssertEqual(ProxyOrchestrator.publishDirectMode(.vpnDisconnected, to: box, stamping: signal).cause, .vpnDisconnected)
        XCTAssertEqual(seenAtStamp.withLockedValue { $0 }, [.upstreamsUnreachable, .none],
                       "the new cause was visible before the signal was stamped")
        XCTAssertEqual(box.withLockedValue { $0.cause }, .vpnDisconnected)
        XCTAssertEqual(signal.current.completed, 2, "an unchanged cause is not a transition")
    }

    // MARK: - Interface name

    @RuntimeActor func testInterfaceNameFollowsTheObserverAndClearsOffConnected() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun4")
        XCTAssertEqual(orchestrator.snapshot.vpnInterfaceName, "utun4")

        // Same verdict, a different tunnel carrying it: no transition, but
        // the name the UI shows follows.
        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun5")
        XCTAssertEqual(orchestrator.snapshot.vpnInterfaceName, "utun5")
        XCTAssertEqual(orchestrator.snapshot.vpnState, .connected)
        XCTAssertTrue(vpnEvents(in: orchestrator.eventLog, since: cutoff).isEmpty,
                      "a name change alone is not a VPN transition")

        await orchestrator.handleVPNStateChange(.reasserting, interfaceName: "utun5")
        XCTAssertNil(orchestrator.snapshot.vpnInterfaceName,
                     "only a connected verdict carries a name, whatever the observer passed")

        await orchestrator.handleVPNStateChange(.connected)
        XCTAssertNil(orchestrator.snapshot.vpnInterfaceName, "an observer that names nothing shows nothing")
    }

    // MARK: - .reasserting → .connected (flap recovery)

    @RuntimeActor func testReassertingToConnectedEmitsFlapRecoveredWithDuration() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        // Wait a measurable interval so the duration field has something
        // non-trivial to report (the test asserts duration >= 0, not a
        // specific value, so we just need any positive elapsed time).
        try await Task.sleep(for: .milliseconds(20))

        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.connected)

        let recovered = event(named: "vpn.flap.recovered", in: orchestrator.eventLog, since: cutoff)
        XCTAssertNotNil(recovered, "Reasserting -> connected must emit vpn.flap.recovered")
        XCTAssertNotNil(recovered?.detail)
        XCTAssertTrue(recovered?.detail?.contains("duration=") ?? false,
                       "Recovered event detail must include flap duration")
        XCTAssertTrue(recovered?.detail?.contains("streamsPreserved=") ?? false,
                       "Recovered event detail must include preserved-stream count")
    }

    /// A reachable upstream says nothing about the tunnel: the wake leaves the flap standing, and the monitor's reading ends it.
    @RuntimeActor func testSystemWakeLeavesAStaleReassertingToTheMonitorsReading() async throws {
        let serverChannel = try await Self.bindNegotiateChallengingUpstream()
        let port = try XCTUnwrap(serverChannel.localAddress?.port)

        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [
            UpstreamProxy(name: "Wake Reachable", host: "127.0.0.1", port: port, priority: 0)
        ]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())
        addTeardownBlock { try await serverChannel.close() }
        addTeardownBlock { await orchestrator.stopProxy() }

        try await orchestrator.startProxy()
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .transientNetworkChange)

        let cutoff = Date()
        await orchestrator.handleSystemWake()

        XCTAssertEqual(orchestrator.snapshot.vpnState, .reasserting, "the wake wrote no VPN state")
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .transientNetworkChange)
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.metrics.vpnFlapCount, 0)
        XCTAssertNil(event(named: "vpn.flap.recovered", in: orchestrator.eventLog, since: cutoff))

        await orchestrator.handleVPNStateChange(.connected)

        XCTAssertEqual(orchestrator.snapshot.vpnState, .connected)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .none)
        XCTAssertNotEqual(orchestrator.snapshot.runtimeStatus.activeUpstream, "DIRECT")
        XCTAssertEqual(orchestrator.eventLog.events.filter { $0.event == "vpn.flap.recovered" }.count, 1)
    }

    // MARK: - Monotonic flap duration (#252)

    /// The wall clock steps back an hour during the flap while the monotonic clock advances two seconds. The duration is the monotonic
    /// two seconds, `lastVpnFlapAt` is the displayed wall time, and the control projection accepts the snapshot.
    @RuntimeActor func testFlapDurationIgnoresABackwardWallClockStep() async throws {
        let clock = SteppableFlapClock()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink(), flapClock: clock.flapClock)
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        clock.step(wall: -3_600, elapsed: .seconds(2))
        await orchestrator.handleVPNStateChange(.connected)

        let metrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(metrics.vpnFlapCount, 1)
        XCTAssertEqual(metrics.vpnFlapTotalDuration, 2, "The duration is the monotonic elapsed time, not the wall-clock difference")
        XCTAssertEqual(metrics.lastVpnFlapAt, clock.wall, "lastVpnFlapAt stays the displayed wall-clock recovery time")
        XCTAssertEqual(event(named: "vpn.flap.recovered", in: orchestrator.eventLog, since: .distantPast)?.detail,
                       "duration=2000ms streamsPreserved=0")
        let projected = try projectToControl(orchestrator.snapshot)
        XCTAssertEqual(projected.vpnFlap.totalDurationSeconds.rawValue, 2)
        XCTAssertEqual(projected.vpnFlap.count.rawValue, 1)
    }

    /// A flap the monitor's reading after a wake ends measures the same way: a wall clock stepped back across sleep leaves the
    /// monotonic duration, which `ContinuousClock` counts through sleep, and the projection accepts it.
    @RuntimeActor func testAFlapEndedAfterAWakeMeasuresItsDurationThroughSleep() async throws {
        let serverChannel = try await Self.bindNegotiateChallengingUpstream()
        let port = try XCTUnwrap(serverChannel.localAddress?.port)
        let clock = SteppableFlapClock()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [UpstreamProxy(name: "Wake Reachable", host: "127.0.0.1", port: port, priority: 0)]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink(), flapClock: clock.flapClock)
        // Teardown blocks run last-in first-out: the proxy stops before its upstream closes.
        addTeardownBlock { try await serverChannel.close() }
        addTeardownBlock { await orchestrator.stopProxy() }

        try await orchestrator.startProxy()
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        clock.step(wall: -86_400, elapsed: .seconds(90))
        await orchestrator.handleSystemWake()
        await orchestrator.handleVPNStateChange(.connected)

        XCTAssertEqual(orchestrator.snapshot.vpnState, .connected)
        let metrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(metrics.vpnFlapCount, 1)
        XCTAssertEqual(metrics.vpnFlapTotalDuration, 90)
        XCTAssertEqual(metrics.lastVpnFlapAt, clock.wall)
        XCTAssertEqual(event(named: "vpn.flap.recovered", in: orchestrator.eventLog, since: .distantPast)?.detail,
                       "duration=90000ms streamsPreserved=0")
        let projected = try projectToControl(orchestrator.snapshot)
        XCTAssertEqual(projected.vpnFlap.totalDurationSeconds.rawValue, 90)
    }

    /// Successive flaps accumulate monotonic durations however the wall clock moves between and during them.
    @RuntimeActor func testFlapDurationsAccumulateMonotonicallyAcrossWallClockSteps() async throws {
        let clock = SteppableFlapClock()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink(), flapClock: clock.flapClock)
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        for (wall, elapsed) in [(-7_200.0, Duration.milliseconds(500)), (3_600, .seconds(1)), (-60, .milliseconds(250))] {
            await orchestrator.handleVPNStateChange(.reasserting)
            clock.step(wall: wall, elapsed: elapsed)
            await orchestrator.handleVPNStateChange(.connected)
            clock.step(wall: -30, elapsed: .seconds(5))
        }

        let metrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(metrics.vpnFlapCount, 3)
        XCTAssertEqual(metrics.vpnFlapTotalDuration, 1.75, accuracy: 1e-9)
        XCTAssertEqual(try projectToControl(orchestrator.snapshot).vpnFlap.totalDurationSeconds.rawValue, 1.75, accuracy: 1e-9)
    }

    // MARK: - .disconnected(.userInitiated)

    @RuntimeActor func testUserInitiatedDisconnectSetsVpnDisconnectedCauseImmediately() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))

        XCTAssertEqual(orchestrator.snapshot.vpnState, .disconnected(reason: .userInitiated))
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected,
                       ".disconnected(.userInitiated) -> .vpnDisconnected immediately, no probe")
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.activeUpstream, "DIRECT")

        let userEvt = event(named: "vpn.disconnected.user", in: orchestrator.eventLog, since: cutoff)
        XCTAssertNotNil(userEvt, "User-initiated disconnect must emit vpn.disconnected.user")
        XCTAssertEqual(userEvt?.kind, .vpn)
    }

    @RuntimeActor func testDisconnectKeepsProxyRoutingWhenOnPremProxyProbeSucceeds() async throws {
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(StaticRawHTTPResponseHandler(
                    response:
                        "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                        "Proxy-Authenticate: Negotiate\r\n" +
                        "Content-Length: 0\r\n" +
                        "\r\n"
                ))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { serverChannel.close(promise: nil) }

        let port = try XCTUnwrap(serverChannel.localAddress?.port)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [
            UpstreamProxy(name: "On-prem proxy", host: "127.0.0.1", port: port, priority: 0)
        ]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())

        try await orchestrator.startProxy()
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        XCTAssertEqual(orchestrator.snapshot.vpnState, .disconnected(reason: .userInitiated))
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .none,
                       "On-prem VPN-off should keep proxy-aware routing when the upstream proxy probe succeeds")
        XCTAssertNotEqual(orchestrator.snapshot.runtimeStatus.activeUpstream, "DIRECT")
    }

    // MARK: - .disconnected(.networkLost)

    @RuntimeActor func testNetworkLostDisconnectEmitsLostEventAtWarningSeverity() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.disconnected(reason: .networkLost))

        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected)
        XCTAssertNotNil(event(named: "vpn.disconnected.lost", in: orchestrator.eventLog, since: cutoff),
                        ".networkLost must emit vpn.disconnected.lost (distinct from .user)")
    }

    // MARK: - .disconnected → .connected (real outage recovery)

    @RuntimeActor func testReconnectAfterDisconnectEmitsConnectedAndResetsBreakers() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected)

        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.connected)

        let connectedEvt = event(named: "vpn.connected", in: orchestrator.eventLog, since: cutoff)
        XCTAssertNotNil(connectedEvt, ".disconnected -> .connected must emit vpn.connected")
        // Cause derives from probe + config. With empty upstreams, expected = .noUpstreamsConfigured.
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .noUpstreamsConfigured,
                       "Empty upstreams => probe falls through to .noUpstreamsConfigured cause")
    }

    // MARK: - Idempotence

    @RuntimeActor func testRepeatedSameStateProducesNoEventStorm() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        // Establish the .connected state, then count VPN events emitted so far.
        // Subsequent identical .connected calls must NOT add to that count.
        await orchestrator.handleVPNStateChange(.connected)
        let baselineCount = orchestrator.eventLog.events.filter { $0.kind == .vpn }.count

        // Fire .connected several more times — should be no-ops because the
        // state is unchanged (the guard at the top of handleVPNStateChange
        // catches this).
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.connected)

        let afterCount = orchestrator.eventLog.events.filter { $0.kind == .vpn }.count
        XCTAssertEqual(afterCount, baselineCount,
                       "Repeated identical VPN states must not produce duplicate events " +
                       "(baseline=\(baselineCount), after-3-repeats=\(afterCount))")
    }

    // MARK: - A blind reading (.unknown mid-session)

    /// A store read that fails mid-flap reports `.unknown`, then the recovery reports `.connected`. The recovery ends the flap
    /// that started before the gap: it is counted, with the duration from the flap's start, and reported as recovered.
    @RuntimeActor func testAFlapRecoveredAfterABlindReadingIsCountedFromTheFlapsStart() async throws {
        let clock = SteppableFlapClock()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink(), flapClock: clock.flapClock)
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        clock.step(wall: 2, elapsed: .seconds(2))
        await orchestrator.handleVPNStateChange(.unknown)
        XCTAssertEqual(orchestrator.snapshot.vpnState, .unknown, "the snapshot shows the blind reading")
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .transientNetworkChange, "a blind reading holds the flap's routing")
        clock.step(wall: 1, elapsed: .seconds(1))
        let connectsBefore = orchestrator.eventLog.events.filter { $0.event == "vpn.connected" }.count
        await orchestrator.handleVPNStateChange(.connected)

        let metrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(metrics.vpnFlapCount, 1)
        XCTAssertEqual(metrics.vpnFlapTotalDuration, 3, "the flap is measured from its start, across the blind reading")
        XCTAssertEqual(orchestrator.eventLog.events.filter { $0.event == "vpn.flap.recovered" }.compactMap(\.detail),
                       ["duration=3000ms streamsPreserved=0"])
        XCTAssertEqual(orchestrator.eventLog.events.filter { $0.event == "vpn.connected" }.count, connectsBefore,
                       "the recovery is a flap's, not a cold start's")
    }

    /// A blind reading between two `.connected` reports is not a reconnect: the VPN never went anywhere this runtime saw.
    @RuntimeActor func testABlindReadingBetweenTwoConnectedReportsIsNotAReconnect() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }
        await orchestrator.handleVPNStateChange(.connected)
        let cause = orchestrator.snapshot.directModeCause
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.unknown)
        XCTAssertEqual(orchestrator.snapshot.vpnState, .unknown)
        await orchestrator.handleVPNStateChange(.connected)

        XCTAssertEqual(orchestrator.snapshot.vpnState, .connected)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, cause)
        let fired = orchestrator.eventLog.events.filter { $0.timestamp >= cutoff }.map(\.event)
        for name in ["vpn.reconnecting", "vpn.connected", "pac.routes_invalidated", "dns.transports_reset"] {
            XCTAssertFalse(fired.contains(name), "\(name) after a blind reading: \(fired)")
        }
    }

    /// A blind reading after a disconnect, then `.connected`, is the reconnect: the VPN came back from the outage.
    @RuntimeActor func testAReconnectAfterABlindReadingIsAReconnect() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        await orchestrator.handleVPNStateChange(.unknown)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected, "a blind reading holds the outage's routing")
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.connected)

        let fired = orchestrator.eventLog.events.filter { $0.timestamp >= cutoff }
        XCTAssertNotNil(fired.first { $0.event == "vpn.connected" })
        XCTAssertEqual(fired.first { $0.event == "dns.transports_reset" }?.detail, "source=vpn_reconnected")
    }

    // MARK: - Cause derivation priority (VPN signal > probe)

    @RuntimeActor func testVPNDisconnectedOverridesProbeDerivedCause() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        // Empty upstreams => probe-derived would be .noUpstreamsConfigured.
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .noUpstreamsConfigured)

        // VPN-driven .vpnDisconnected should override probe-derived cause.
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected,
                       "VPN-driven cause must win over probe-derived cause")
    }

    @RuntimeActor func testReassertingOverridesProbeDerivedCause() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)

        XCTAssertEqual(orchestrator.snapshot.directModeCause, .transientNetworkChange,
                       ".reasserting overrides any probe-derived cause")
    }

    // MARK: - Phase 6 (revised): orchestrator no longer coalesces
    //
    // Rapid-flap coalescing moved to the VPN monitor's VPNFlapTimer via the min-visible
    // debounce (vpnFlapMinVisibleSeconds). Sub-window flaps never reach the
    // orchestrator; every .reasserting we see here is a real (super-min-visible)
    // flap event. Coalesce-specific orchestrator tests deleted; VPNFlapTimerTests
    // and its model check cover the debounce.

    // MARK: - Phase 7: VPN flap telemetry counters

    /// `vpn.flap.recovered` (.reasserting -> .connected) is the ONLY transition
    /// that increments the four flap-telemetry counters on `ProxyMetrics`.
    /// Verifies the wiring added in Phase 7: count, total-duration accumulator,
    /// last-flap timestamp, and streams-preserved tally all advance together.
    @RuntimeActor func testFlapRecoveryIncrementsTelemetryMetrics() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        let beforeMetrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(beforeMetrics.vpnFlapCount, 0)
        XCTAssertEqual(beforeMetrics.vpnFlapTotalDuration, 0)
        XCTAssertNil(beforeMetrics.lastVpnFlapAt)
        XCTAssertEqual(beforeMetrics.streamsPreservedAcrossFlaps, 0)

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)

        // Sleep so duration > 0; the test asserts > 0, not a specific value.
        try await Task.sleep(for: .milliseconds(20))

        let recoveryMoment = Date()
        await orchestrator.handleVPNStateChange(.connected)

        let afterMetrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(afterMetrics.vpnFlapCount, 1,
                       "Single .reasserting -> .connected must increment vpnFlapCount by exactly 1")
        XCTAssertGreaterThan(afterMetrics.vpnFlapTotalDuration, 0,
                              "vpnFlapTotalDuration must accumulate the elapsed flap window")
        // Timestamp recorded at recovery — within a small tolerance of the
        // moment we observed.
        if let lastFlapAt = afterMetrics.lastVpnFlapAt {
            XCTAssertEqual(lastFlapAt.timeIntervalSince(recoveryMoment), 0, accuracy: 1.0,
                           "lastVpnFlapAt must be set to the recovery moment, not a stale value")
        } else {
            XCTFail("lastVpnFlapAt must be set on flap recovery")
        }
        // No active tunnels in this orchestrator (empty upstreams, no clients),
        // so streamsPreservedAcrossFlaps stays at 0 — but the path has been
        // exercised.
        XCTAssertEqual(afterMetrics.streamsPreservedAcrossFlaps, 0,
                       "No active tunnels => streamsPreservedAcrossFlaps stays 0")
    }

    /// `.disconnected` transitions (user-initiated or networkLost) must NOT
    /// increment the flap counters — they're outage events, not flaps. The
    /// flap timer's debounce already absorbs blips silently; flap metrics
    /// represent only successful recovery from the .reasserting state.
    @RuntimeActor func testDisconnectedTransitionDoesNotIncrementFlapMetrics() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let beforeFlapCount = orchestrator.snapshot.runtimeStatus.metrics.vpnFlapCount

        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.metrics.vpnFlapCount, beforeFlapCount,
                       ".userInitiated disconnect is an outage, not a flap — metrics unchanged")

        await orchestrator.handleVPNStateChange(.connected)
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.metrics.vpnFlapCount, beforeFlapCount,
                       ".disconnected -> .connected (real outage recovery) is not a flap recovery")
    }

    /// Multiple successive flaps each contribute an increment. Sub-window
    /// blips never reach the orchestrator (VPNFlapTimer absorbs them),
    /// so every transition we see here is a real flap and counts.
    @RuntimeActor func testMultipleFlapsAccumulateCounters() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)

        for _ in 0..<3 {
            await orchestrator.handleVPNStateChange(.reasserting)
            try await Task.sleep(for: .milliseconds(5))
            await orchestrator.handleVPNStateChange(.connected)
        }

        let metrics = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(metrics.vpnFlapCount, 3,
                       "Three flap-recovery cycles must yield vpnFlapCount=3")
        XCTAssertGreaterThan(metrics.vpnFlapTotalDuration, 0)
        XCTAssertNotNil(metrics.lastVpnFlapAt)
    }

    // MARK: - stopProxy activeConnections preservation

    /// `.all` and `.idleOnly` clear the snapshot entirely; `.allButDedicated`
    /// retains tunnel entries so the UI keeps visibility of long-lived
    /// CONNECT/SOCKS tunnels that survive a config-driven listener restart.
    ///
    /// This locks down the contract that the `applyConfigChange` proxy-restart
    /// path (`stopProxy(scope: .allButDedicated)`) must NOT drop the UI's view
    /// of tunnels whose data plane rides out the restart. The design doc's
    /// Active Stream Preservation section promises `activeConnections` stays
    /// populated across such transitions; the equivalent `.reasserting` /
    /// `.disconnected` flap path already honors that, and the config-reload
    /// path now does too.
    @RuntimeActor func testPreservedActiveConnectionsDropsEverythingForAllAndIdleOnly() async {
        let tunnel = ActiveConnectionInfo(
            destination: "example.com:443",
            upstream: "proxy-a.example.test:8080",
            method: "CONNECT",
            tunnel: true
        )
        let exchange = ActiveConnectionInfo(
            destination: "http://example.com/",
            upstream: "proxy-a.example.test:8080",
            method: "GET",
            tunnel: false
        )

        for scope in [CloseScope.all, .idleOnly] {
            let preserved = ProxyOrchestrator.preservedActiveConnections(
                from: [tunnel, exchange],
                scope: scope
            )
            XCTAssertTrue(preserved.isEmpty,
                          "\(scope) is a clean-slate policy — tunnels and exchanges both go.")
        }
    }

    @RuntimeActor func testPreservedActiveConnectionsKeepsTunnelsForAllButDedicated() async {
        let tunnelID = UUID()
        let exchangeID = UUID()
        let tunnel = ActiveConnectionInfo(
            id: tunnelID,
            destination: "example.com:443",
            upstream: "proxy-a.example.test:8080",
            method: "CONNECT",
            tunnel: true
        )
        let exchange = ActiveConnectionInfo(
            id: exchangeID,
            destination: "http://example.com/",
            upstream: "proxy-a.example.test:8080",
            method: "GET",
            tunnel: false
        )

        let preserved = ProxyOrchestrator.preservedActiveConnections(
            from: [tunnel, exchange],
            scope: .allButDedicated
        )

        XCTAssertEqual(preserved.map(\.id), [tunnelID],
                       ".allButDedicated must retain tunnel entries (their byte-relay " +
                       "channels ride out the listener restart) and drop non-tunnel " +
                       "exchange entries (whose pool connections are closed here).")
    }

    @RuntimeActor func testPreservedActiveConnectionsIsStableForEmptyInput() async {
        for scope in [CloseScope.all, .allButDedicated, .idleOnly] {
            XCTAssertTrue(
                ProxyOrchestrator.preservedActiveConnections(from: [], scope: scope).isEmpty,
                "Empty input yields empty output for \(scope)"
            )
        }
    }

    /// `stopProxy` zeroes the cumulative flap-telemetry counters. Both the
    /// design doc Phase 7 ("cumulative counters are reset on stop") and the
    /// OverviewView `showsTelemetry` comment depend on this — without the
    /// reset, the strip would reappear on next start carrying activity from a
    /// prior session, lying about the new cycle.
    @RuntimeActor func testStopProxyResetsFlapTelemetryCounters() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()

        // Drive one flap-recovery cycle so all four counters become non-zero.
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        try await Task.sleep(for: .milliseconds(5))
        await orchestrator.handleVPNStateChange(.connected)

        let mid = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(mid.vpnFlapCount, 1, "Pre-condition: flap counter advanced")
        XCTAssertGreaterThan(mid.vpnFlapTotalDuration, 0)
        XCTAssertNotNil(mid.lastVpnFlapAt)

        await orchestrator.stopProxy()

        let after = orchestrator.snapshot.runtimeStatus.metrics
        XCTAssertEqual(after.vpnFlapCount, 0, "stopProxy must reset vpnFlapCount")
        XCTAssertEqual(after.vpnFlapTotalDuration, 0, "stopProxy must reset vpnFlapTotalDuration")
        XCTAssertNil(after.lastVpnFlapAt, "stopProxy must clear lastVpnFlapAt")
        XCTAssertEqual(after.streamsPreservedAcrossFlaps, 0,
                       "stopProxy must reset streamsPreservedAcrossFlaps")
    }

    @RuntimeActor func testUnknownVPNKeepsProxyRoutingWhenProxyProbeIsUsable() async throws {
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(StaticRawHTTPResponseHandler(
                    response:
                        "HTTP/1.1 407 Proxy Authentication Required\r\n" +
                        "Proxy-Authenticate: Negotiate\r\n" +
                        "Content-Length: 0\r\n" +
                        "\r\n"
                ))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { serverChannel.close(promise: nil) }

        let port = try XCTUnwrap(serverChannel.localAddress?.port)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [
            UpstreamProxy(name: "On-prem proxy", host: "127.0.0.1", port: port, priority: 0)
        ]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())

        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        XCTAssertEqual(orchestrator.snapshot.vpnState, .unknown)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .none,
                       "Cold-start unknown VPN state must preserve proxy-aware routing when the upstream behaves like a proxy")
        XCTAssertNotEqual(orchestrator.snapshot.runtimeStatus.activeUpstream, "DIRECT")
    }

    @RuntimeActor func testUnknownVPNFallsBackToDirectWhenEndpointIsReachableButNotAProxy() async throws {
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(StaticRawHTTPResponseHandler(
                    response:
                        "HTTP/1.1 400 Bad Request\r\n" +
                        "Content-Length: 0\r\n" +
                        "\r\n"
                ))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { serverChannel.close(promise: nil) }

        let port = try XCTUnwrap(serverChannel.localAddress?.port)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [
            UpstreamProxy(name: "Not a proxy", host: "127.0.0.1", port: port, priority: 0)
        ]
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())

        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        XCTAssertEqual(orchestrator.snapshot.vpnState, .unknown)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .vpnDisconnected,
                       "Cold-start unknown VPN state should route directly when the configured endpoint is not proxy-usable")
        XCTAssertEqual(orchestrator.snapshot.runtimeStatus.activeUpstream, "DIRECT")
    }

    @RuntimeActor func testConnectedVPNMarks503ProxyAsUpstreamsUnreachableWithFastReprobe() async throws {
        let response = MutableRawHTTPResponse(
            "HTTP/1.1 407 Proxy Authentication Required\r\n" +
            "Proxy-Authenticate: Negotiate\r\n" +
            "Content-Length: 0\r\n" +
            "\r\n"
        )
        let serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(MutableRawHTTPResponseHandler(response: response))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { serverChannel.close(promise: nil) }

        let port = try XCTUnwrap(serverChannel.localAddress?.port)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = [
            UpstreamProxy(name: "Overloaded proxy", host: "127.0.0.1", port: port, priority: 0)
        ]
        let logger = RecordingLogSink(minLevel: .debug)
        let orchestrator = ProxyOrchestrator(config: config, logger: logger)

        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .none)

        response.update(
            "HTTP/1.1 503 Service Unavailable\r\n" +
            "Content-Length: 0\r\n" +
            "\r\n"
        )
        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.connected)

        XCTAssertEqual(orchestrator.snapshot.vpnState, .connected)
        XCTAssertEqual(orchestrator.snapshot.directModeCause, .upstreamsUnreachable)
        XCTAssertEqual(ProxyOrchestrator.directReprobeInterval(for: .upstreamsUnreachable), 15)
        let entered = event(named: "direct_mode.entered", in: orchestrator.eventLog, since: cutoff)
        XCTAssertEqual(entered?.kind, .routing)
        XCTAssertEqual(entered?.detail, "cause=upstreamsUnreachable prior=none")
        XCTAssertTrue(logger.containsMessage("Entering direct mode (cause: upstreamsUnreachable).", at: .notice))
    }

    // MARK: - Reactions skipped while proxy is stopped

    @RuntimeActor func testHandleVPNStateChangeIsNoOpWhileProxyStopped() async throws {
        let orchestrator = makeOrchestrator()
        // Don't start the proxy.
        let cutoff = Date()
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))

        // Snapshot still mirrors the state (UI cares even when proxy is
        // stopped) but no routing reaction fired. The path sweeps are the
        // exception: sockets a restart preserved still strand (#156).
        XCTAssertEqual(orchestrator.snapshot.vpnState, .disconnected(reason: .userInitiated))
        let deadline = ContinuousClock.now + .seconds(3)
        while !vpnEvents(in: orchestrator.eventLog, since: cutoff).contains(where: {
            $0.detail?.hasPrefix("transition=disconnected phase=paths pass=0 ") ?? false
        }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let fired = vpnEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertFalse(fired.isEmpty)
        XCTAssertTrue(fired.allSatisfy { $0.event == "vpn.tunnels_migrated" && ($0.detail?.contains("phase=paths") ?? false) },
                      "VPN events must not fire while proxy is stopped (no listener to react): \(fired.compactMap(\.detail))")
    }
}

/// A flap clock whose wall and monotonic readings a test steps by hand. The monotonic base is one real `ContinuousClock` reading, so
/// every instant is a valid one; only offsets from it are chosen by the test.
private final class SteppableFlapClock: Sendable {
    private struct Readings {
        var wall: Date
        var elapsed: ContinuousClock.Instant
    }

    private let readings = NIOLockedValueBox(Readings(wall: Date(timeIntervalSince1970: 1_800_000_000), elapsed: ContinuousClock.now))

    var wall: Date { readings.withLockedValue { $0.wall } }

    var flapClock: VPNFlapClock {
        VPNFlapClock(
            wallNow: { [readings] in readings.withLockedValue { $0.wall } },
            elapsedNow: { [readings] in readings.withLockedValue { $0.elapsed } }
        )
    }

    func step(wall seconds: TimeInterval, elapsed: Duration) {
        readings.withLockedValue {
            $0.wall += seconds
            $0.elapsed = $0.elapsed.advanced(by: elapsed)
        }
    }
}

private final class StaticRawHTTPResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let response: String
    private var accumulated = ByteBufferAllocator().buffer(capacity: 512)

    init(response: String) {
        self.response = response
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated.writeBuffer(&buffer)
        guard let request = accumulated.getString(
            at: accumulated.readerIndex,
            length: accumulated.readableBytes
        ), request.contains("\r\n\r\n") else {
            return
        }

        var out = context.channel.allocator.buffer(capacity: response.utf8.count)
        out.writeString(response)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
        accumulated.clear()
    }
}

private final class MutableRawHTTPResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String

    init(_ response: String) {
        self.storage = response
    }

    func update(_ response: String) {
        lock.lock()
        storage = response
        lock.unlock()
    }

    func current() -> String {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class MutableRawHTTPResponseHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let response: MutableRawHTTPResponse
    private var accumulated = ByteBufferAllocator().buffer(capacity: 512)

    init(response: MutableRawHTTPResponse) {
        self.response = response
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        accumulated.writeBuffer(&buffer)
        guard let request = accumulated.getString(
            at: accumulated.readerIndex,
            length: accumulated.readableBytes
        ), request.contains("\r\n\r\n") else {
            return
        }

        let response = response.current()
        var out = context.channel.allocator.buffer(capacity: response.utf8.count)
        out.writeString(response)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
        accumulated.clear()
    }
}

/// Phase 4 reprobe-cadence tests. The contract is slow for expected direct
/// states and fast for the unexpected `.upstreamsUnreachable` state.
final class DirectModeReprobeIntervalTests: XCTestCase {

    func testExpectedCausesReprobeSlowly() {
        XCTAssertEqual(ProxyOrchestrator.directReprobeInterval(for: .vpnDisconnected), 60)
        XCTAssertEqual(ProxyOrchestrator.directReprobeInterval(for: .noUpstreamsConfigured), 60)
    }

    func testUnexpectedCauseReprobeFast() {
        XCTAssertEqual(ProxyOrchestrator.directReprobeInterval(for: .upstreamsUnreachable), 15)
    }
}

/// Phase 4 tests `ConnectionPool.resetCircuitsAfterFlap()`. The pool's
/// breaker state is per-upstream; the reset must be applied to ALL upstreams
/// while preserving each one's EWMA latency.
final class ResetCircuitsAfterFlapTests: XCTestCase {

    func testResetCircuitsClosesOpenBreakerAndPreservesEWMA() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let upstream = ScriptedUpstream { _, line in line.hasPrefix("CONNECT ") ? .status(502) : .ok }
        try await upstream.start(group: group)
        // Back-to-back refusals trip the breaker; the reset tested here is independent of the trip mechanism.
        var config = ProxyConfig.testFixture()
        config.circuitBreakerWindowSeconds = 0
        config.upstreams = [UpstreamProxy(name: "scripted", host: "127.0.0.1", port: upstream.port, priority: 0)]
        let pool = ConnectionPool(group: group, logger: DiscardingLogSink(), configProvider: { [config] in config },
                                  authenticatorProvider: { _ in MockAuthenticator(scheme: "Basic", token: "fixture") })
        let proxy = config.upstreams[0]

        // A served request is the latency baseline, so EWMA is non-nil.
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "http://baseline.test/")
        head.headers.add(name: "Host", value: "baseline.test")
        _ = try await pool.exchange(head: head, body: nil).get()
        let beforeEWMA = pool.upstreamStatuses().first { $0.id == proxy.id }?.ewmaLatencyMS
        XCTAssertNotNil(beforeEWMA)

        await pool.failTunnels(through: proxy, count: config.circuitFailureThreshold)
        let opened = pool.upstreamStatuses().first { $0.id == proxy.id }
        XCTAssertEqual(opened?.circuitState, .open, "Pre-condition: circuit is open after threshold failures")

        pool.resetCircuitsAfterFlap()

        let after = pool.upstreamStatuses().first { $0.id == proxy.id }
        XCTAssertEqual(after?.circuitState, .closed,
                       "Breaker must be closed after resetCircuitsAfterFlap")
        XCTAssertEqual(after?.consecutiveFailures, 0)
        XCTAssertNil(after?.openUntil)
        XCTAssertEqual(after?.ewmaLatencyMS, beforeEWMA,
                       "EWMA latency MUST be preserved (the upstream itself didn't change)")

        pool.closeAll()
        try await upstream.stop()
        try await group.shutdownGracefully()
    }
}
