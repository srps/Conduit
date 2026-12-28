// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOConcurrencyHelpers
import NIOPosix
import XCTest
@testable import ProxyKernel

/// Asserts the orchestrator emits a `dns.transports_reset` structured event
/// (kind `.health`, detail `source=<reason>`) at the three call sites that
/// recycle the DNS forwarder's DoH `URLSession`s after a network event:
///
///   * `handleSystemWake()` — wake from sleep.
///   * `handleVPNStateChange(.reasserting → .connected)` — flap recovered.
///   * `handleVPNStateChange(.disconnected → .connected)` — outage recovered.
///
/// The implementation lives in `LocalDNSForwarder.resetUpstreamTransports(reason:)`
/// + `ProxyOrchestrator.resetDNSTransportsForRecovery(source:)`. These tests
/// pin the *event surface* (kind, name, source tag, count) so log pipelines
/// and `pmctl events` can group on it without parsing prose. Mechanical reset
/// behaviour is covered by `DNSForwarderIntegrationTests`.
final class DNSTransportRecoveryTests: XCTestCase {

    @RuntimeActor private func makeOrchestrator() -> ProxyOrchestrator {
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        return ProxyOrchestrator(config: config, logger: DiscardingLogSink())
    }

    @RuntimeActor private func transportResetEvents(
        in log: RuntimeEventLog,
        since: Date
    ) -> [RuntimeEvent] {
        log.events.filter { $0.event == "dns.transports_reset" && $0.timestamp >= since }
    }

    // MARK: - handleNetworkPath

    private static func wifi(gateway: String = "192.168.1.1", satisfied: Bool = true) -> NetworkPathState {
        NetworkPathState(
            status: satisfied ? .satisfied : .unsatisfied,
            interfaces: [.init(name: "en0", type: "wifi")],
            gateways: [gateway],
            supportsIPv4: true, supportsIPv6: true, supportsDNS: true
        )
    }

    @RuntimeActor private func startOrchestratorWithDNS() async throws -> ProxyOrchestrator {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        var config = orchestrator.config
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        await orchestrator.applyConfigChange(config)
        await orchestrator.startDNS()
        XCTAssertEqual(orchestrator.snapshot.dnsRunState, .running, "DNS forwarder must bind for this test")
        return orchestrator
    }

    /// The forwarder refuses lookups while the path is unsatisfied (#292), so
    /// every material path change tells it the status, whether or not it runs.
    @RuntimeActor func testNetworkPathStatusReachesTheForwarder() async throws {
        let orchestrator = makeOrchestrator()
        XCTAssertTrue(orchestrator.dnsForwarder.networkPathSatisfied, "satisfied until a path says otherwise")

        orchestrator.invalidateNetworkPath(Self.wifi(satisfied: false))
        XCTAssertFalse(orchestrator.dnsForwarder.networkPathSatisfied)

        await orchestrator.handleNetworkPath(Self.wifi())
        XCTAssertTrue(orchestrator.dnsForwarder.networkPathSatisfied)
    }

    @RuntimeActor func testDirectCachesFollowThePathAndWakeEvenWithDNSStopped() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let first = try await AnsweringDoHProvider.start(group: group, ip: "192.0.2.18")
        addTeardownBlock { try await first.channel.close().get() }
        let second = try await AnsweringDoHProvider.start(group: group, ip: "192.0.2.19")
        addTeardownBlock { try await second.channel.close().get() }
        let orchestrator = makeOrchestrator()
        let resolver = orchestrator.originResolver
        let target = "169.254.1.1:80"
        defer { LinkLocalFailureMemo.resetShared() }
        func expect(_ provider: AnsweringDoHProvider, _ ip: String, line: UInt = #line) async throws {
            orchestrator.config.dohProviders = ["http://127.0.0.1:\(provider.port)/dns-query"]
            let answer = try await resolver.resolveOrigin(host: "origin.example", port: 443, on: group.next()).get()
            XCTAssertEqual(answer.ipAddress, ip, "the origin must match the current path (#200)", line: line)
        }

        _ = orchestrator.settleNetworkPath(Self.wifi())
        try await expect(first, "192.0.2.18")
        LinkLocalFailureMemo.shared.recordFailure(target: target)
        _ = orchestrator.settleNetworkPath(Self.wifi())
        try await expect(second, "192.0.2.18")
        XCTAssertNotNil(LinkLocalFailureMemo.shared.recentFailure(target: target), "an identical report preserves the memo")

        let changed = Self.wifi(gateway: "192.168.1.2")
        orchestrator.invalidateNetworkPath(changed)
        try await expect(second, "192.0.2.19")
        XCTAssertNil(LinkLocalFailureMemo.shared.recentFailure(target: target))
        LinkLocalFailureMemo.shared.recordFailure(target: target)
        _ = orchestrator.settleNetworkPath(changed)
        try await expect(first, "192.0.2.18")
        XCTAssertNil(LinkLocalFailureMemo.shared.recentFailure(target: target))

        LinkLocalFailureMemo.shared.recordFailure(target: target)
        await orchestrator.handleSystemWake()
        try await expect(second, "192.0.2.19")
        XCTAssertNil(LinkLocalFailureMemo.shared.recentFailure(target: target))

        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun4")
        try await expect(first, "192.0.2.18")
        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun4")
        try await expect(second, "192.0.2.18")
        await orchestrator.handleVPNStateChange(.connected, interfaceName: "utun5")
        try await expect(second, "192.0.2.19")
    }

    @RuntimeActor func testNetworkChangeEmitsTransportResetWhenDNSRunning() async throws {
        let orchestrator = try await startOrchestratorWithDNS()
        defer { Task { @RuntimeActor in await orchestrator.stopDNS(); await orchestrator.stopProxy() } }

        let cutoff = Date()
        let acted = await orchestrator.handleNetworkPath(Self.wifi())

        XCTAssertTrue(acted, "the first path is always acted on")
        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertEqual(resets.count, 1)
        XCTAssertEqual(resets.first?.detail, "source=network_change")

        let invalidation = try XCTUnwrap(orchestrator.eventLog.events.last { $0.event == "network.path_invalidated" })
        XCTAssertEqual(invalidation.kind, .health)
        XCTAssertEqual(
            invalidation.detail,
            "dns=reset pac_routes=off changed=initial "
                + "path=satisfied; interfaces en0/wifi; gateways 192.168.1.1; supports ipv4,ipv6,dns"
        )
        XCTAssertLessThanOrEqual(invalidation.timestamp, resets[0].timestamp, "the path event precedes what it decided")
        let change = try XCTUnwrap(orchestrator.eventLog.events.last { $0.event == "network.path_changed" })
        XCTAssertEqual(change.kind, .health)
        XCTAssertEqual(
            change.detail,
            "satisfied=true pac=refresh changed=initial unchanged_before=0 "
                + "path=satisfied; interfaces en0/wifi; gateways 192.168.1.1; supports ipv4,ipv6,dns"
        )
    }

    /// #101: `NWPathMonitor` delivered an update every ~75 s for hours with
    /// nothing material changed, and each one reset the DoH transports and
    /// refetched the PAC. Identical updates must do neither.
    @RuntimeActor func testIdenticalPathUpdatesResetNothing() async throws {
        let orchestrator = try await startOrchestratorWithDNS()
        defer { Task { @RuntimeActor in await orchestrator.stopDNS(); await orchestrator.stopProxy() } }
        await orchestrator.handleNetworkPath(Self.wifi())

        let cutoff = Date()
        var acted = 0
        for _ in 0..<20 {
            if await orchestrator.handleNetworkPath(Self.wifi()) { acted += 1 }
        }

        let since = orchestrator.eventLog.events.filter { $0.timestamp >= cutoff }
        XCTAssertEqual(acted, 0)
        XCTAssertEqual(transportResetEvents(in: orchestrator.eventLog, since: cutoff).count, 0)
        XCTAssertEqual(since.filter { $0.event == "network.path_invalidated" }.count, 0, "nothing material moved")
        XCTAssertEqual(since.filter { $0.event == "network.path_changed" }.count, 0,
                       "no path_changed, so no pac=refresh")
        let unchanged = since.filter { $0.event == "network.path_unchanged" }
        XCTAssertEqual(unchanged.compactMap { $0.detail?.split(separator: " ").first.map(String.init) },
                       ["count=1", "count=2", "count=4", "count=8", "count=16"],
                       "coalesced: counts 1, 2, 4, 8, 16 of 20")
    }

    /// A Wi-Fi roam keeps the interface and moves the gateway. It must still
    /// act, and the event and NOTICE line must say what moved.
    @RuntimeActor func testGatewayChangeResetsOnceAndNamesTheField() async throws {
        let logger = RecordingLogSink(minLevel: .notice)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        let orchestrator = ProxyOrchestrator(config: config, logger: logger)
        try await orchestrator.startProxy()
        await orchestrator.startDNS()
        defer { Task { @RuntimeActor in await orchestrator.stopDNS(); await orchestrator.stopProxy() } }
        XCTAssertEqual(orchestrator.snapshot.dnsRunState, .running, "DNS forwarder must bind for this test")
        await orchestrator.handleNetworkPath(Self.wifi())
        for _ in 0..<3 { await orchestrator.handleNetworkPath(Self.wifi()) }

        let cutoff = Date()
        let acted = await orchestrator.handleNetworkPath(Self.wifi(gateway: "10.0.0.1"))

        XCTAssertTrue(acted)
        XCTAssertEqual(transportResetEvents(in: orchestrator.eventLog, since: cutoff).count, 1)
        let invalidation = try XCTUnwrap(orchestrator.eventLog.events.last { $0.event == "network.path_invalidated" })
        XCTAssertEqual(
            invalidation.detail,
            "dns=reset pac_routes=off changed=gateways gateways=192.168.1.1->10.0.0.1 "
                + "path=satisfied; interfaces en0/wifi; gateways 10.0.0.1; supports ipv4,ipv6,dns"
        )
        let change = try XCTUnwrap(orchestrator.eventLog.events.last { $0.event == "network.path_changed" })
        XCTAssertEqual(
            change.detail,
            "satisfied=true pac=refresh changed=gateways unchanged_before=3 gateways=192.168.1.1->10.0.0.1 "
                + "path=satisfied; interfaces en0/wifi; gateways 10.0.0.1; supports ipv4,ipv6,dns"
        )
        XCTAssertLessThanOrEqual(invalidation.timestamp, change.timestamp, "the leading edge runs before the refresh")
        let line = try XCTUnwrap(logger.entries().last { $0.message.hasPrefix("Network path changed") })
        XCTAssertEqual(line.level, .notice, "proxy.log keeps NOTICE and above")
        XCTAssertTrue(line.message.contains("gateways=192.168.1.1->10.0.0.1"), line.message)
        XCTAssertLessThanOrEqual(change.timestamp, line.timestamp)
    }

    /// The event is the record and the log line derives from it (AGENTS:
    /// structured events first). An unsatisfied path decides "skip" inside
    /// the same event rather than through a second one (#40).
    @RuntimeActor func testNetworkChangeEmitsThePathEventBeforeItsLogLine() async throws {
        let logger = RecordingLogSink(minLevel: .info)
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        let orchestrator = ProxyOrchestrator(config: config, logger: logger)
        await orchestrator.handleNetworkPath(Self.wifi())

        let cutoff = Date()
        await orchestrator.handleNetworkPath(Self.wifi(satisfied: false))

        let change = try XCTUnwrap(orchestrator.eventLog.events.last { $0.event == "network.path_changed" })
        XCTAssertEqual(change.kind, .health)
        XCTAssertEqual(
            change.detail,
            "satisfied=false pac=skipped_unsatisfied changed=status unchanged_before=0 "
                + "status=satisfied->unsatisfied path=unsatisfied; interfaces en0/wifi; gateways 192.168.1.1; supports ipv4,ipv6,dns"
        )
        let line = try XCTUnwrap(logger.entries().last { $0.message.hasPrefix("Network path changed (status=satisfied->unsatisfied)") })
        XCTAssertEqual(line.level, .notice)
        XCTAssertLessThanOrEqual(change.timestamp, line.timestamp)
        XCTAssertFalse(
            orchestrator.eventLog.events.contains { $0.timestamp >= cutoff && $0.event == "pac.refresh_skipped" },
            "the skip is a token on the path event, not a second event"
        )
        XCTAssertTrue(transportResetEvents(in: orchestrator.eventLog, since: cutoff).isEmpty, "DNS was not running")
    }

    /// #198, #292: the first lookup has no time left to re-run after cancellation. A second lookup starts
    /// on the new path and caches its result during the burst. Settlement drops that result (#200).
    @RuntimeActor func testSettlementDropsAnAnswerCachedAfterTheLeadingEdge() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let upstream = HeldDNSUpstream()
        let server = try await DatagramBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(upstream) }
            .bind(host: "127.0.0.1", port: 0).get()
        var config = GenericDefaults.shared.makeConfig()
        config.localPort = 0
        config.upstreams = []
        config.dnsForwarderEnabled = true
        config.dnsForwarderPort = 0
        // The forwarder asks its first internal server for every name before DoH: here, the held local socket.
        config.dnsEntries = [DomainDNSEntry(domain: "corp.internal.test", servers: ["127.0.0.1"])]
        var tuning = DNSForwarderTuning()
        tuning.internalServerPort = try XCTUnwrap(server.localAddress?.port)
        tuning.internalAttemptTimeout = .seconds(5)
        tuning.lookupWindow = .zero
        let orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())
        orchestrator.dnsForwarder = LocalDNSForwarder(
            group: group, logger: DiscardingLogSink(), configProvider: { [config] in config }, tuning: tuning
        )
        try await orchestrator.startProxy()
        await orchestrator.startDNS()
        let replies = HeldDNSUpstream()
        let client = try await DatagramBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(replies) }
            .bind(host: "127.0.0.1", port: 0).get()
        addTeardownBlock {
            try await client.close().get()
            try await server.close().get()
            await orchestrator.stopDNS()
            await orchestrator.stopProxy()
        }
        XCTAssertEqual(orchestrator.snapshot.dnsRunState, .running, "DNS forwarder must bind for this test")
        let forwarderPort = try XCTUnwrap(orchestrator.dnsForwarder.listeningPort)
        await orchestrator.handleNetworkPath(Self.wifi(gateway: "192.168.1.1"))
        func send(_ query: [UInt8]) async throws {
            var buffer = client.allocator.buffer(capacity: query.count)
            buffer.writeBytes(query)
            try await client.writeAndFlush(AddressedEnvelope(
                remoteAddress: try SocketAddress(ipAddress: "127.0.0.1", port: forwarderPort), data: buffer
            )).get()
        }

        // A query on the old path, held at the upstream.
        try await send(DNSWireFormat.buildQuery(domain: "old.example.com", txID: 0x1234))
        _ = try await upstream.waitForQuery()

        // The path changes while the query is out: its leading edge cancels the query, which gets no reply and stores nothing.
        XCTAssertTrue(orchestrator.invalidateNetworkPath(Self.wifi(gateway: "10.0.0.1")))
        let released = ContinuousClock.now + .seconds(5)
        while orchestrator.dnsForwarder.inFlightQueryCount > 0, ContinuousClock.now < released {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(orchestrator.dnsForwarder.inFlightQueryCount, 0, "the old path's query ended")
        let reply = try? await replies.waitForQuery(within: .milliseconds(200))
        XCTAssertNil(reply, "and got no SERVFAIL")
        XCTAssertEqual(orchestrator.dnsForwarder.cachedResponseCount, 0)

        // A query during the settle is answered and stored.
        try await send(DNSWireFormat.buildQuery(domain: "held.example.com", txID: 0x1235))
        let held = try await upstream.waitForQuery()
        var answer = server.allocator.buffer(capacity: 64)
        answer.writeBytes(try XCTUnwrap(DNSWireFormat.synthesizeDirectResponse(originalQuery: held.query, ip: "192.0.2.80")))
        try await server.writeAndFlush(AddressedEnvelope(remoteAddress: held.from, data: answer)).get()
        let deadline = ContinuousClock.now + .seconds(5)
        while orchestrator.dnsForwarder.cachedResponseCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(orchestrator.dnsForwarder.cachedResponseCount, 1, "the answer during the settle was stored")

        // The burst settles.
        let cutoff = Date()
        await orchestrator.handleNetworkPath(Self.wifi(gateway: "10.0.0.1"))
        XCTAssertEqual(orchestrator.dnsForwarder.cachedResponseCount, 0, "the settle drops it")
        let cleared = orchestrator.eventLog.events.filter { $0.event == "dns.response_cache_cleared" && $0.timestamp >= cutoff }
        XCTAssertEqual(cleared.map(\.detail), ["source=network_settled entries=1"])
        XCTAssertEqual(transportResetEvents(in: orchestrator.eventLog, since: cutoff).count, 0, "the settle keeps the transports")

        // A settle with no change since the last one clears nothing.
        let quiet = Date()
        await orchestrator.handleNetworkPath(Self.wifi(gateway: "10.0.0.1"))
        XCTAssertTrue(orchestrator.eventLog.events.filter { $0.event == "dns.response_cache_cleared" && $0.timestamp >= quiet }.isEmpty)
    }

    /// recordQuery calls onMetrics after the final cancellation check and before a validated answer is stored.
    func testAnAnswerPastCancellationCannotRepopulateAClearedCache() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let provider = try await AnsweringDoHProvider.start(group: group, ip: "192.0.2.18")
        addTeardownBlock { try await provider.channel.close().get() }
        var config = ProxyConfig.testFixture()
        config.dnsEntries = []
        config.upstreams = []
        config.dohProviders = ["http://127.0.0.1:\(provider.port)/dns-query"]
        let beforeStore = NIOLockedValueBox<(@Sendable () -> Void)?>(nil)
        let stale = NIOLockedValueBox(0)
        let forwarder = LocalDNSForwarder(
            group: group, logger: DiscardingLogSink(), configProvider: { config },
            onMetrics: {
                let action = beforeStore.withLockedValue { action in
                    defer { action = nil }
                    return action
                }
                action?()
            },
            eventSink: { event in
                if event.event == "dns.response_cache_stale" { stale.withLockedValue { $0 += 1 } }
            }
        )
        try await forwarder.start(host: "127.0.0.1", port: 0)
        addTeardownBlock { await forwarder.stop() }
        let port = try XCTUnwrap(forwarder.listeningPort)
        for reason in ["system_wake", "network_change", "network_settled"] {
            let name = "cache-\(reason.replacingOccurrences(of: "_", with: "-")).example"
            beforeStore.withLockedValue { action in
                action = { [weak forwarder] in
                    if reason != "network_settled" { forwarder?.resetUpstreamTransports(reason: reason) }
                    if reason != "system_wake" { _ = forwarder?.clearResponseCache(reason: "network_settled") }
                }
            }
            let old = try await SplitDNSProbe.resolve(name, port: port)
            XCTAssertEqual(old, "192.0.2.18")
            XCTAssertEqual(forwarder.cachedResponseCount, 0, "A completed lookup crossed \(reason). Fence the write under the cache lock (#200)")
            let hits = forwarder.metricCounts?.cacheHits
            let fresh = try await SplitDNSProbe.resolve(name, port: port)
            XCTAssertEqual(fresh, old)
            XCTAssertEqual(forwarder.metricCounts?.cacheHits, hits, "The next lookup must miss after \(reason) (#200)")
            XCTAssertEqual(forwarder.cachedResponseCount, 1)
            let repeated = try await SplitDNSProbe.resolve(name, port: port)
            XCTAssertEqual(repeated, fresh)
            XCTAssertEqual(forwarder.metricCounts?.cacheHits, hits.map { $0 + 1 }, "Cache the new generation's answer after \(reason) (#200)")
            XCTAssertEqual(forwarder.clearResponseCache(reason: "test"), 1, "The count must come from the locked clear (#200)")
        }
        XCTAssertEqual(stale.withLockedValue { $0 }, 1, "Report the late stores once per burst (#200)")
    }

    // MARK: - handleSystemWake

    @RuntimeActor func testSystemWakeEmitsTransportResetWithSystemWakeSource() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        // Prime: walk through a stable .connected state so wake has a real
        // baseline to recover into.
        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        await orchestrator.handleSystemWake()

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertEqual(resets.count, 1, "System wake must emit exactly one dns.transports_reset")
        XCTAssertEqual(resets.first?.kind, .health,
                       "dns.transports_reset must be classified as a health event so menu-bar / pmctl group it with upstream probes")
        XCTAssertEqual(resets.first?.detail, "source=system_wake",
                       "Source tag pins the call site so log pipelines can group on it")
    }

    // MARK: - .reasserting -> .connected (flap recovery)

    @RuntimeActor func testFlapRecoveryEmitsTransportResetWithFlapSource() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.reasserting)
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.connected)

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertEqual(resets.count, 1, "Flap recovery must emit exactly one dns.transports_reset")
        XCTAssertEqual(resets.first?.detail, "source=vpn_flap_recovered",
                       "Source tag distinguishes flap from full reconnect")
    }

    // MARK: - .disconnected -> .connected (real-outage recovery)

    @RuntimeActor func testReconnectAfterDisconnectEmitsTransportResetWithReconnectSource() async throws {
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .userInitiated))
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.connected)

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertEqual(resets.count, 1, "Reconnect must emit exactly one dns.transports_reset")
        XCTAssertEqual(resets.first?.detail, "source=vpn_reconnected",
                       "Source tag distinguishes full reconnect from sub-window flap")
    }

    // MARK: - Negative cases

    @RuntimeActor func testReassertingTransitionDoesNotEmitTransportReset() async throws {
        // The flap *start* is a silent-grace transition — no reset until
        // recovery. The reset is what restores reachable transports; tearing
        // them down at flap-start would orphan in-flight DoH lookups for the
        // duration of the grace window.
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        await orchestrator.handleVPNStateChange(.reasserting)

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertTrue(resets.isEmpty,
                      ".reasserting (grace start) must NOT recycle transports — recovery is what triggers the reset")
    }

    @RuntimeActor func testRepeatedConnectedStateProducesNoTransportResetStorm() async throws {
        // Idempotence guard at the top of handleVPNStateChange short-circuits
        // duplicate states. Confirm the reset path also benefits — no event
        // storm if a flaky observer fires .connected repeatedly.
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        for _ in 0..<5 {
            await orchestrator.handleVPNStateChange(.connected)
        }

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        XCTAssertTrue(resets.isEmpty,
                      "Repeated identical .connected calls must not re-trigger transport resets")
    }

    // MARK: - End-to-end transition sequence

    @RuntimeActor func testFullNetworkTransitionEmitsExactlyThreeTransportResets() async throws {
        // The `network-transition` scenario: wake → flap → reconnect.
        // Each phase emits exactly one reset with its own source tag. The
        // full sequence is the contract pmctl/menu-bar consume to render
        // recovery progress.
        let orchestrator = makeOrchestrator()
        try await orchestrator.startProxy()
        defer { Task { @RuntimeActor in await orchestrator.stopProxy() } }

        await orchestrator.handleVPNStateChange(.connected)
        let cutoff = Date()

        await orchestrator.handleSystemWake()
        await orchestrator.handleVPNStateChange(.reasserting)
        await orchestrator.handleVPNStateChange(.connected)
        await orchestrator.handleVPNStateChange(.disconnected(reason: .networkLost))
        await orchestrator.handleVPNStateChange(.connected)

        let resets = transportResetEvents(in: orchestrator.eventLog, since: cutoff)
        let sources = resets.compactMap { $0.detail }
        XCTAssertEqual(resets.count, 3,
                       "Wake + flap + reconnect must emit three resets (got \(sources))")
        XCTAssertEqual(Set(sources), [
            "source=system_wake",
            "source=vpn_flap_recovered",
            "source=vpn_reconnected"
        ], "Each phase must carry its distinct source tag")
    }
}

/// An upstream DNS server on a loopback socket that answers nothing by itself: it keeps the first query it receives, and where from,
/// for the test to answer when it chooses.
private final class HeldDNSUpstream: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>
    struct Held: Sendable {
        let query: [UInt8]
        let from: SocketAddress
    }
    private let lock = NSLock()
    private var held: Held?
    struct NoQueryReached: Error {}

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let envelope = unwrapInboundIn(data)
        let bytes = Array(envelope.data.readableBytesView)
        lock.withLock { if held == nil { held = Held(query: bytes, from: envelope.remoteAddress) } }
    }

    /// Waits, bounded, for the next query, and takes it.
    func waitForQuery(within window: Duration = .seconds(5)) async throws -> Held {
        let deadline = ContinuousClock.now + window
        while ContinuousClock.now < deadline {
            let taken: Held? = lock.withLock {
                defer { held = nil }
                return held
            }
            if let taken { return taken }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NoQueryReached()
    }
}
