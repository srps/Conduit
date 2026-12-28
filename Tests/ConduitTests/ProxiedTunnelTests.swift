// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ProxyKernel

/// Value tests for proxied tunnel definitions, session limits and the tunnel listen host. The end-to-end wire protocol
/// test runs through the real forwarder in `TunnelForwarderTests`.
final class ProxiedTunnelTests: XCTestCase {

    // MARK: - TunnelDefinition backward compatibility

    func testTunnelDefinitionDefaultsProxiedFalse() {
        let def = TunnelDefinition(localPort: 27017, remoteHost: "cosmos.example.com", remotePort: 10255)
        XCTAssertFalse(def.proxied)
        XCTAssertEqual(def.label, "")
    }

    func testTunnelDefinitionProxiedTrue() {
        let def = TunnelDefinition(localPort: 27017, remoteHost: "cosmos.example.com", remotePort: 10255, proxied: true, label: "CosmosDB")
        XCTAssertTrue(def.proxied)
        XCTAssertEqual(def.effectiveLabel, "CosmosDB")
    }

    func testTunnelDefinitionEffectiveLabelFallback() {
        let def = TunnelDefinition(localPort: 5432, remoteHost: "pg.internal.corp", remotePort: 5432, proxied: true)
        XCTAssertEqual(def.effectiveLabel, "5432→pg.internal.corp:5432")
    }

    func testTunnelDefinitionDecodesWithoutProxiedField() throws {
        let json = """
        {"id":"00000000-0000-0000-0000-000000000001","localPort":27017,"remoteHost":"example.com","remotePort":10255,"enabled":true}
        """
        let def = try JSONDecoder().decode(TunnelDefinition.self, from: Data(json.utf8))
        XCTAssertFalse(def.proxied)
        XCTAssertEqual(def.label, "")
    }

    // MARK: - Session tracker

    func testSessionTrackerEnforcesGlobalLimit() {
        let tracker = TunnelSessionTracker(limits: .init(maxGlobal: 2, maxPerTunnel: 10))
        let first = tracker.makeListener(), second = tracker.makeListener(), third = tracker.makeListener()
        XCTAssertTrue(tracker.tryAcquire(first))
        XCTAssertTrue(tracker.tryAcquire(second))
        XCTAssertFalse(tracker.tryAcquire(third), "Should reject when global limit reached")
        tracker.release(first)
        XCTAssertTrue(tracker.tryAcquire(third), "Should allow after release")
    }

    func testSessionTrackerEnforcesPerTunnelLimit() {
        let tracker = TunnelSessionTracker(limits: .init(maxGlobal: 100, maxPerTunnel: 2))
        let first = tracker.makeListener(), second = tracker.makeListener()
        XCTAssertTrue(tracker.tryAcquire(first))
        XCTAssertTrue(tracker.tryAcquire(first))
        XCTAssertFalse(tracker.tryAcquire(first), "Should reject when per-tunnel limit reached")
        XCTAssertTrue(tracker.tryAcquire(second), "Different tunnel should still work")
    }

    func testDrainingChildrenReturnOnlyTheirOwnSlotsAfterRestart() {
        let tracker = TunnelSessionTracker(limits: .init(maxGlobal: 2, maxPerTunnel: 1))
        let old = tracker.makeListener(), other = tracker.makeListener()
        XCTAssertTrue(tracker.tryAcquire(old))
        XCTAssertTrue(tracker.tryAcquire(other))
        XCTAssertEqual(tracker.totalActiveSessions, 2)
        tracker.reset()
        XCTAssertEqual(tracker.totalActiveSessions, 0)
        let current = tracker.makeListener()
        XCTAssertFalse(tracker.tryAcquire(current), "draining children still hold both global slots (#437)")
        tracker.release(other)
        XCTAssertFalse(tracker.tryAcquire(other), "a late child from a stopped listener cannot use the freed slot (#437)")
        XCTAssertTrue(tracker.tryAcquire(current))
        tracker.release(old)
        XCTAssertEqual(tracker.totalActiveSessions, 1, "an older close must not subtract a current session (#437)")
        XCTAssertFalse(tracker.tryAcquire(current), "the replacement still holds its own slot")
        XCTAssertTrue(tracker.tryAcquire(tracker.makeListener()), "the old close did free global capacity")
        tracker.release(current)
        XCTAssertEqual(tracker.totalActiveSessions, 1)
    }

    // MARK: - Config tunnel limits

    func testTunnelSessionLimitsDefaults() {
        let config = ProxyConfig.testFixture()
        XCTAssertEqual(config.maxTunnelSessions, 128)
        XCTAssertEqual(config.maxSessionsPerTunnel, 32)
    }

    func testTunnelSessionLimitsDecodeWhenMissing() throws {
        let json = #"{}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(ProxyConfig.self, from: json)
        XCTAssertEqual(config.maxTunnelSessions, 128)
        XCTAssertEqual(config.maxSessionsPerTunnel, 32)
    }

    // MARK: - Gateway mode tunnel listen host

    func testEffectiveTunnelListenHostAlwaysLoopback() {
        var config = ProxyConfig.testFixture()
        XCTAssertEqual(config.effectiveTunnelListenHost, "127.0.0.1")
        config.gatewayMode = true
        XCTAssertEqual(config.effectiveTunnelListenHost, "127.0.0.1",
                       "Tunnel listen host must stay loopback even in gateway mode")
        XCTAssertEqual(config.effectiveListenHost, "0.0.0.0",
                       "Main proxy listen host should still be 0.0.0.0 in gateway mode")
        config.gatewayMode = false
        config.localHost = "0.0.0.0"
        XCTAssertEqual(config.effectiveTunnelListenHost, "127.0.0.1",
                       "Tunnel listen host must stay loopback even when localHost is 0.0.0.0")
        config.localHost = "10.0.0.5"
        XCTAssertEqual(config.effectiveTunnelListenHost, "127.0.0.1",
                       "Tunnel listen host must stay loopback for any custom localHost")
    }
}
