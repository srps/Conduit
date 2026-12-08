// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ConduitShared
@testable import HelperSupport
@testable import PlatformMac
@testable import ProxyKernel

final class VPNDNSOverridePublisherTests: XCTestCase {
    private let service = "com.cisco.anyconnect"
    private let servers = ["192.0.2.53", "198.51.100.53"]
    private let owner: pid_t = 4_242
    private var key: [String: VPNDNSValue] { VPNDNSOverridePublisher.ownKey(port: HelperConstants.vpnDNSOverrideRelayPort) }

    private final class Rig {
        let store = FakeVPNDNSStore()
        let relay = FakeDNSFailoverRelay()
        var outcomes: [VPNDNSOverrideOutcome] = []
        let expiry = VPNDNSOverrideExpiry()
        var clock: UInt64 = 1_000_000_000_000
        lazy var publisher = VPNDNSOverridePublisher(
            store: store, relay: relay, now: { [unowned self] in clock }, expiry: expiry
        ) { [unowned self] in
            outcomes.append($0)
        }

        /// The watchdog's check at `seconds` past the rig's clock, off the publisher's loop.
        func expire(after seconds: Double) -> Bool? {
            expiry.expire(now: clock + UInt64(seconds * 1_000_000_000)) { store.removeOwnKey() }
        }

        /// One helper tick, `VPNDNSOverridePublisher.tickSeconds` after the last.
        func tick() {
            clock += UInt64(VPNDNSOverridePublisher.tickSeconds) * 1_000_000_000
            publisher.tick()
        }
    }

    private func rig(connected: Bool = true, relay: Bool = true) -> Rig {
        let rig = Rig()
        if connected { rig.store.connectFullTunnel(service, servers: servers) }
        if relay { _ = rig.relay.start(targetPort: 5053) }
        return rig
    }

    private func armed(_ rig: Rig) -> Rig {
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        return rig
    }

    func testTheKeyIsADomainlessSupplementalResolverAtTheRelay() {
        XCTAssertEqual(key, [
            "ServerAddresses": .strings(["127.0.0.1"]),
            "ServerPort": .number(HelperConstants.vpnDNSOverrideRelayPort),
            "SupplementalMatchDomains": .strings([""]),
            "SupplementalMatchOrders": .numbers([0]),
        ])
    }

    func testAnArmPublishesWhileEverythingHolds() {
        let rig = armed(rig())
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertTrue(rig.publisher.published)
        XCTAssertEqual(rig.relay.mode, .conduit)
        XCTAssertEqual(rig.relay.servers, servers)
        XCTAssertEqual(rig.outcomes, [
            .armed(service: service, servers: 2, owner: owner),
            .published(service: service, port: HelperConstants.vpnDNSOverrideRelayPort),
        ])
        XCTAssertEqual(rig.publisher.status(caller: owner), HelperVPNDNSOverrideStatus(
            serviceID: service, servers: servers, published: true, owned: true, port: HelperConstants.vpnDNSOverrideRelayPort
        ))
        XCTAssertEqual(rig.publisher.status(caller: 1)?.owned, false)
    }

    func testAnArmOutOfShapeChangesNothing() {
        let rig = rig()
        for (service, servers) in [
            (service, ["127.0.0.1"]), (service, ["0.0.0.0"]), (service, [String]()), ("a/b", servers),
            (HelperConstants.vpnDNSOverrideServiceID, servers), (service, Array(repeating: "192.0.2.1", count: 17)),
        ] {
            XCTAssertFalse(rig.publisher.arm(service: service, servers: servers, owner: owner), "\(service) \(servers)")
        }
        XCTAssertNil(rig.publisher.arm)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.relay.probes, 0)
    }

    func testEachConditionHoldsTheKeyBackWithItsReason() {
        let cases: [(String, VPNDNSOverrideReason, (Rig) -> Void)] = [
            ("no VPN key", .vpnChanged, { $0.store.clientRemove(self.service) }),
            ("other servers", .vpnChanged, { $0.store.clientRewrite(self.service, servers: ["203.0.113.53"]) }),
            ("a split tunnel", .vpnChanged, {
                $0.store.setTunnel(self.service, .init(dns: [
                    "ServerAddresses": .strings(self.servers), "SupplementalMatchDomains": .strings(["corp.example"]),
                ]))
            }),
            ("not overriding primary", .vpnChanged, {
                $0.store.setTunnel(self.service, .init(dns: ["ServerAddresses": .strings(self.servers)], overridePrimary: false))
            }),
            ("IPv4 withdrawn", .vpnChanged, {
                $0.store.setTunnel(self.service, .init(dns: ["ServerAddresses": .strings(self.servers)], ipv4: false))
            }),
            ("not primary", .vpnChanged, { $0.store.primary = "en0" }),
            ("relay without TCP", .relayStopped, { $0.relay.killTCP() }),
        ]
        for (name, reason, change) in cases {
            let rig = armed(rig())
            change(rig)
            rig.publisher.sync()
            XCTAssertNil(rig.store.ownKey, name)
            XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: reason), name)
            XCTAssertEqual(rig.publisher.status(caller: owner)?.reason, reason.rawValue, name)
            XCTAssertNotNil(rig.publisher.arm, "\(name): the arm is kept")
        }
    }

    func testAKeyAlreadyMatchingAfterAnEmptyEntryIsKept() {
        let rig = rig()
        rig.store.setTunnel(service, .init(dns: [
            "ServerAddresses": .strings(servers), "SupplementalMatchDomains": .strings([]),
        ]))
        _ = armed(rig)
        XCTAssertEqual(rig.store.ownKey, key, "an empty SupplementalMatchDomains is no split tunnel")
    }

    func testLoopbackInTheVPNsKeyIsNeverAFailoverTarget() {
        let rig = rig()
        rig.store.connectFullTunnel(service, servers: servers + ["127.0.0.1", "::", servers[0]])
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        XCTAssertEqual(rig.relay.servers, servers)
        XCTAssertEqual(rig.store.ownKey, key, "the usable servers match the arm")

        rig.store.clientRewrite(service, servers: ["127.0.0.1", "0.0.0.0"])
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, [])
        XCTAssertNil(rig.store.ownKey, "with no failover target the key goes")
    }

    func testTheKeyComesBackOnceTheVPNRepublishes() {
        let rig = armed(rig())
        rig.store.setTunnel(service, .init(dns: ["ServerAddresses": .strings(servers)], ipv4: false))
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey)
        rig.store.connectFullTunnel(service, servers: servers)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAConfigdRestartIsAnsweredByOneRepublish() {
        let rig = armed(rig())
        rig.store.configdRestart()
        XCTAssertNil(rig.store.ownKey)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.outcomes.filter { if case .published = $0 { true } else { false } }.count, 2)
        rig.publisher.sync()
        XCTAssertEqual(rig.outcomes.filter { if case .published = $0 { true } else { false } }.count, 2, "a present key is not written again")
    }

    func testARemovalTheStoreRefusesClosesTheSession() {
        let rig = armed(rig())
        rig.store.failsRemove = true
        rig.publisher.disarm(.disarmed)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.store.sessionsClosed, 1)
        XCTAssertEqual(Array(rig.outcomes.suffix(2)), [
            .removalRefused(service: service), .withdrawn(service: service, reason: .disarmed),
        ])
    }

    func testAFailedReadDuringStopStillRemovesThePublishedKey() {
        let rig = armed(rig())
        rig.store.failsRead = true
        rig.publisher.disarm(.relayStopped)
        XCTAssertNil(rig.store.ownKey, "a failed read is not absence")
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .relayStopped))
    }

    func testARefusedRemovalNobodyCanConfirmStaysPendingUntilAReadShowsTheKeyGone() {
        let rig = armed(rig())
        rig.store.failsRead = true
        rig.store.failsRemove = true
        rig.publisher.disarm(.relayStopped)
        XCTAssertEqual(rig.store.sessionsClosed, 1)
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertTrue(rig.publisher.wantsTicks, "the pending cleanup keeps the ticks going without an arm")
        XCTAssertEqual(Array(rig.outcomes.suffix(2)), [
            .removalRefused(service: service), .cleanupPending(service: service, reason: .relayStopped),
        ])
        XCTAssertFalse(rig.outcomes.contains(.withdrawn(service: service, reason: .relayStopped)), "not reported withdrawn")

        rig.tick()
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.outcomes.filter { $0 == .removalRefused(service: service) }.count, 1, "reported once")

        rig.store.failsRead = false
        rig.tick()
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertFalse(rig.publisher.wantsTicks)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .relayStopped))
    }

    func testWhileACleanupIsPendingTheRelayStaysOnTheVPNsServers() {
        let rig = armed(rig())
        XCTAssertEqual(rig.relay.mode, .conduit)
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.store.clientRewrite(service, servers: ["192.0.2.99"])
        rig.publisher.sync()
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.relay.mode, .vpn, "the key that should be gone sends its lookups where they would go without it")
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "an answered probe does not move it back while the key lingers")
        rig.publisher.relayStarted(caller: owner)
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.store.failsRemove = false
        rig.tick()
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertNil(rig.store.ownKey)
    }

    func testAnUnreadableVPNKeyKeepsTheLastServersButNotTheKey() {
        let rig = armed(rig())
        rig.store.failsVPNRead = true
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, servers, "a failed read is not the servers gone")
        XCTAssertNil(rig.store.ownKey, "nor is it the VPN's key confirmed")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .vpnUnreadable))
        rig.tick()
        XCTAssertEqual(rig.outcomes.filter { if case .failoverServersKept = $0 { true } else { false } }.count, 1, "reported once")
        rig.store.failsVPNRead = false
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
        rig.store.clientRemove(service)
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, [], "a read that shows the key gone does replace them")
    }

    func testDuringAPendingCleanupAnUnreadableVPNKeyKeepsTheFailoverServers() {
        let rig = armed(rig())
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.disarm(.relayStopped)
        XCTAssertTrue(rig.publisher.cleanupPending)
        rig.store.failsVPNRead = true
        rig.tick()
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.relay.servers, servers, "the lingering key still has the VPN's servers behind it")
        XCTAssertEqual(rig.relay.mode, .vpn)
    }

    func testAKeyAClosedSessionStillHoldsIsRemovedOnTheNextTickAndNothingIsPublishedMeanwhile() {
        let rig = armed(rig())
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.disarm(.disarmed)
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertNotNil(rig.store.ownKey)
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        XCTAssertFalse(rig.publisher.published, "no publish over a key awaiting cleanup")
        rig.store.failsRemove = false
        rig.tick()
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertTrue(rig.publisher.published, "the arm publishes once the old key is gone")
    }

    func testAKeyThisSessionDidNotAddIsACollisionAndIsLeftAlone() {
        let rig = rig()
        let foreign = VPNDNSOverridePublisher.ownKey(port: 5_300)
        rig.store.placeForeignKey(foreign)
        _ = armed(rig)
        XCTAssertFalse(rig.publisher.published)
        XCTAssertEqual(rig.outcomes.last, .publishCollision(service: service))
        XCTAssertEqual(rig.store.ownKey, foreign, "someone else's key survives the arm")

        rig.tick()
        rig.publisher.disarm(.disarmed)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, foreign, "and the tick, the disarm and the sync after it")
        XCTAssertFalse(rig.outcomes.contains { if case .withdrawn = $0 { true } else { false } })

        rig.store.endSession()
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        XCTAssertEqual(rig.store.ownKey, key, "once the path is free the arm publishes")
    }

    func testAPublishTheStoreRefusesIsReportedAndRetriedOnTheNextSync() {
        let rig = rig()
        rig.store.failsPublish = true
        _ = armed(rig)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .publishFailed(service: service))
        XCTAssertTrue(rig.outcomes.last!.isFailure)
        XCTAssertEqual(rig.publisher.status(caller: owner)?.reason, "publish_failed")
        rig.store.failsPublish = false
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testTheOwnersExitWithdrawsAndLeavesTheRelayOnTheVPN() {
        let rig = armed(rig())
        rig.publisher.ownerExited(owner + 1)
        XCTAssertNotNil(rig.store.ownKey, "another pid's exit changes nothing")
        rig.publisher.ownerExited(owner)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.publisher.arm)
        XCTAssertEqual(rig.relay.mode, .vpn)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .ownerExited))
        XCTAssertEqual(rig.relay.servers, servers, "the relay keeps the VPN's servers to fail over to")
    }

    func testTwoRefusedTicksWithdrawAndAnAnswerBringsItBack() {
        let rig = armed(rig())
        rig.relay.verdict = .refused
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "one refusal keeps the key")
        XCTAssertEqual(rig.relay.mode, .vpn, "but the relay fails over at once")
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetRefused))
        rig.relay.verdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .conduit)
    }

    func testThreeSilentTicksWithdraw() {
        let rig = armed(rig())
        rig.relay.verdict = .silent
        rig.tick()
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
    }

    func testAnAlternatingStreakWithdrawsOnceNothingWasConfirmedForTheBound() {
        let rig = armed(rig())
        for verdict in [DNSFailoverProbeOutcome.silent, .refused] {
            rig.relay.verdict = verdict
            rig.tick()
            XCTAssertEqual(rig.store.ownKey, key, "within the bound, no streak complete")
        }
        rig.relay.verdict = .silent
        rig.tick()
        XCTAssertNil(rig.store.ownKey, "30 s with no confirmed answer, whatever the reasons")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent), "the last reason is reported")
    }

    func testAFailingProbeSocketKeepsTheModeButWithdrawsOnTheBound() {
        let rig = armed(rig())
        rig.relay.verdict = .failed("Too many open files")
        rig.tick()
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .conduit, "the helper's own socket says nothing about the forwarder")
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetUnverified))
        rig.relay.verdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "an answer confirms it again")
    }

    func testASyncPastTheBoundWithdrawsWithoutWaitingForATick() {
        let rig = armed(rig())
        rig.clock += 31 * 1_000_000_000
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey, "no tick ran, and the last answer is 31 s old")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetUnverified))
    }

    func testAKeyGonePastTheBoundIsNotRepublishedOnAnOldAnswer() {
        let rig = armed(rig())
        rig.clock += 31 * 1_000_000_000
        rig.store.configdRestart()
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey, "the cached probe is too old to publish on")
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "an answered probe confirms it again")
    }

    func testTheWatchdogRemovesTheKeyAtTheBoundWhileTheLoopIsHeld() {
        let rig = armed(rig())
        XCTAssertNil(rig.expire(after: 29.9), "within the bound")
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.expire(after: 30), true, "at the bound, with no tick and no sync")
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.expire(after: 40), "once")

        rig.clock += 30 * 1_000_000_000
        rig.publisher.checkExpiry()
        XCTAssertFalse(rig.publisher.published)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetUnverified))
        XCTAssertNil(rig.expire(after: 60), "nothing published, nothing due")
    }

    func testAKeyAnotherSessionAddsAfterTheWatchdogTookOursIsLeftAlone() {
        let rig = armed(rig())
        XCTAssertEqual(rig.expire(after: 30), true)
        let foreign = VPNDNSOverridePublisher.ownKey(port: 5300)
        rig.store.placeForeignKey(foreign)
        rig.clock += 30 * 1_000_000_000
        rig.publisher.disarm(.disarmed)
        XCTAssertEqual(rig.store.ownKey, foreign, "the loop's next step knows the watchdog took its key")
        XCTAssertFalse(rig.publisher.published)
        XCTAssertEqual(rig.outcomes.filter { if case .withdrawn = $0 { true } else { false } },
                       [.withdrawn(service: service, reason: .targetUnverified)])
    }

    /// The own key's reads, with the watchdog's wake run on its own thread right after the first one.
    private final class WatchdogAfterRead: VPNDNSStore, @unchecked Sendable {
        let store: FakeVPNDNSStore
        var afterOwnKeyRead: (() -> Void)?

        init(_ store: FakeVPNDNSStore) { self.store = store }

        func dns(service: String) -> VPNDNSRead { store.dns(service: service) }
        func overridesPrimary(service: String) -> Bool { store.overridesPrimary(service: service) }
        func primaryService() -> String? { store.primaryService() }
        func publishOwnKey(_ value: [String: VPNDNSValue]) -> VPNDNSPublishResult { store.publishOwnKey(value) }
        func removeOwnKey() -> Bool { store.removeOwnKey() }
        func closeSession() { store.closeSession() }

        func ownKeyState() -> VPNDNSOwnKeyState {
            let state = store.ownKeyState()
            afterOwnKeyRead?()
            afterOwnKeyRead = nil
            return state
        }
    }

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    func testTheOldDeadlineCannotTakeTheKeyFromATickThatConfirmedIt() {
        let fake = FakeVPNDNSStore()
        fake.connectFullTunnel(service, servers: servers)
        let store = WatchdogAfterRead(fake)
        let relay = FakeDNSFailoverRelay()
        _ = relay.start(targetPort: 5053)
        let expiry = VPNDNSOverrideExpiry()
        let clock = Box<UInt64>(1_000_000_000_000)
        let publisher = VPNDNSOverridePublisher(store: store, relay: relay, now: { clock.value }, expiry: expiry) { _ in }
        XCTAssertTrue(publisher.arm(service: service, servers: servers, owner: owner))
        let oldDeadline = clock.value + 30 * 1_000_000_000
        clock.value = oldDeadline

        let removed = Box<Bool??>(nil)
        let woke = DispatchSemaphore(value: 0)
        let wokeDuringTick = Box(false)
        store.afterOwnKeyRead = {
            Thread {
                removed.value = .some(expiry.expire(now: oldDeadline) { fake.removeOwnKey() })
                woke.signal()
            }.start()
            wokeDuringTick.value = woke.wait(timeout: .now() + 0.2) == .success
        }
        publisher.tick()
        XCTAssertFalse(wokeDuringTick.value, "the watchdog's wake waits for the tick's step to end")
        // Read `removed` only after the watchdog's signal: polling it races the watchdog's write.
        if !wokeDuringTick.value {
            XCTAssertEqual(woke.wait(timeout: .now() + 5), .success, "the watchdog's wake finishes after the tick")
        }

        XCTAssertEqual(removed.value, .some(nil), "the tick confirmed the key, so the old deadline is gone")
        XCTAssertEqual(fake.ownKey, key)
        XCTAssertTrue(publisher.published)
    }

    func testAWatchdogRemovalTheStoreRefusesIsRetriedAtTheNextWake() {
        let rig = armed(rig())
        rig.store.failsRemove = true
        XCTAssertEqual(rig.expire(after: 30), false)
        XCTAssertEqual(rig.store.ownKey, key)
        rig.store.failsRemove = false
        XCTAssertEqual(rig.expire(after: 30.25), true, "still due, with no loop step in between")
        XCTAssertNil(rig.store.ownKey)
    }

    func testEachConfirmedTickMovesTheDeadline() {
        let rig = armed(rig())
        rig.tick()
        XCTAssertNil(rig.expire(after: 25), "35 s after the arm, 25 s after the last answer")
        XCTAssertEqual(rig.expire(after: 30), true)
    }

    func testAnAnswerWithinTheBoundRestartsIt() {
        let rig = armed(rig())
        rig.relay.verdict = .refused
        rig.tick()
        rig.relay.verdict = .answered
        rig.tick()
        rig.relay.verdict = .failed("socket")
        rig.tick()
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "the restart grace: one refusal, then an answer, costs no withdrawal")
    }

    func testAChangedPrimaryServiceRenewsTheRelaysServerSockets() {
        let rig = armed(rig())
        rig.tick()
        XCTAssertEqual(rig.relay.socketRenewals, 0)
        rig.store.primary = "other-service"
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.socketRenewals, 1)
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.socketRenewals, 1, "only a change renews them")
    }

    func testATCPFailureAloneFailsTheTick() {
        let rig = armed(rig())
        rig.relay.tcpVerdict = .silent
        for _ in 0..<3 { rig.tick() }
        XCTAssertNil(rig.store.ownKey, "both halves must answer")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
        XCTAssertTrue(rig.outcomes.contains { $0.logLine.contains("udp=answered tcp=silent") })
    }

    func testAProbeAnswerCannotHideAForwarderThatDropsEveryRealQuery() {
        let rig = armed(rig())
        for tick in 1...3 {
            rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: tick * 4, lastUnanswered: true)
            rig.tick()
        }
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
        XCTAssertTrue(rig.outcomes.contains(.queriesUnanswered(service: service, transport: .udp, unanswered: 4, recheck: .silent)))
    }

    func testOnceRealQueriesGoUnansweredOnlyAnAnswerToOneEndsIt() {
        let rig = armed(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 4, lastUnanswered: true)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn)
        for _ in 0..<2 {
            XCTAssertEqual(rig.store.ownKey, key, "within the bound")
            rig.tick()
            XCTAssertEqual(rig.relay.mode, .vpn, "the probe answers, but Conduit has had no real query to answer")
        }
        XCTAssertNil(rig.store.ownKey, "30 s after the last confirmed answer")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
        rig.publisher.relayStarted(caller: owner)
        XCTAssertEqual(rig.relay.mode, .vpn, "a relay start does not send the lookups back either")

        rig.relay.recheckVerdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "Conduit answered the question it had dropped")
        XCTAssertEqual(rig.relay.mode, .conduit)
        rig.tick()
        XCTAssertEqual(rig.relay.rechecked, Array(repeating: .udp, count: 4), "no recheck once real queries are known to be answered")
    }

    func testAnArmDoesNotEndTheFailure() {
        let rig = armed(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 4, lastUnanswered: true)
        rig.tick()
        rig.publisher.disarm(.disarmed)
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        XCTAssertNil(rig.store.ownKey, "the arm's own probe is screened the same way")
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 1, unanswered: 4, lastUnanswered: false)
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "a real query Conduit answered ends it")
    }

    func testAQueryLostBetweenTicksIsSeenByAReArmAndTheTickAfterIt() {
        let rig = armed(rig())
        rig.tick()
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 1, lastUnanswered: true)
        XCTAssertTrue(rig.publisher.arm(service: service, servers: servers, owner: owner))
        XCTAssertNil(rig.store.ownKey, "the re-arm's probe is screened against the loss")
        XCTAssertEqual(rig.relay.mode, .vpn, "and the relay stops sending lookups to a Conduit that drops them")
        rig.tick()
        XCTAssertNil(rig.store.ownKey, "and the tick after it still sees it")
        XCTAssertEqual(rig.relay.mode, .vpn)
        XCTAssertEqual(rig.relay.rechecked, [.udp, .udp])
    }

    func testSomeUnansweredQueriesBesideAnsweredOnesAreProgress() {
        let rig = armed(rig())
        for tick in 1...4 {
            rig.relay.progress[.udp] = DNSFailoverProgress(answered: tick * 10, unanswered: tick, lastUnanswered: false)
            rig.tick()
        }
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAnswersBeforeTheLastDroppedQueryDoNotEndTheFailure() {
        let rig = armed(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 10, unanswered: 1, lastUnanswered: true)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "Conduit answered, then dropped the latest one")
        XCTAssertEqual(rig.relay.rechecked, [.udp])
    }

    func testUDPAnswersDoNotEndATCPFailureAndOnlyATCPRecheckDoes() {
        let rig = armed(rig())
        rig.relay.progress[.tcp] = DNSFailoverProgress(answered: 0, unanswered: 1, lastUnanswered: true)
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 20, unanswered: 0, lastUnanswered: false)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "UDP answered after the dropped TCP query")
        XCTAssertEqual(rig.relay.rechecked, [.tcp], "the recheck goes over the half that failed")
        XCTAssertTrue(rig.outcomes.contains(.queriesUnanswered(service: service, transport: .tcp, unanswered: 1, recheck: .silent)))
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 40, unanswered: 0, lastUnanswered: false)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "nor do later UDP answers")
        rig.relay.recheckVerdict = .answered
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .conduit)
        XCTAssertEqual(rig.relay.rechecked, [.tcp, .tcp, .tcp])
    }

    func testAnArmWhoseProbeFailsWaitsForAnAnsweredTick() {
        let rig = rig()
        rig.relay.verdict = .refused
        _ = armed(rig)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.publisher.status(caller: owner)?.reason, "target_refused")
        rig.relay.verdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testARelayStartedByAnotherCallerFailsOverUntilAProbeAnswers() {
        let rig = armed(rig())
        rig.publisher.relayStarted(caller: owner + 1)
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.publisher.relayStarted(caller: owner)
        XCTAssertEqual(rig.relay.mode, .conduit)
        rig.publisher.relayRestarted()
        XCTAssertEqual(rig.relay.mode, .vpn, "a relay that came back while armed waits for the next probe")
    }

    func testDisarmAndRelayStopWithdraw() {
        let rig = armed(rig())
        rig.relay.stop()
        rig.publisher.disarm(.relayStopped)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.publisher.arm)
        XCTAssertNil(rig.publisher.status(caller: owner))
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .relayStopped))
        let count = rig.outcomes.count
        rig.publisher.disarm(.disarmed)
        XCTAssertEqual(rig.outcomes.count, count, "nothing published, nothing withdrawn")
    }

    func testWithoutAnArmAKeyThisSessionDidNotAddIsLeftAlone() {
        let rig = rig()
        rig.store.placeForeignKey(key)
        rig.publisher.sync()
        rig.publisher.disarm(.disarmed)
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testOutcomeLinesNameNoServerAddress() {
        let rig = armed(rig())
        rig.relay.verdict = .silent
        for _ in 0..<3 { rig.tick() }
        rig.store.failsRemove = true
        _ = rig.store.publishOwnKey(key)
        rig.publisher.disarm(.disarmed)
        for outcome in rig.outcomes {
            XCTAssertFalse(outcome.logLine.contains("192.0.2"), outcome.logLine)
            XCTAssertTrue(outcome.logLine.hasPrefix("vpn-dns-override "), outcome.logLine)
        }
    }

    func testFailoverServersFilterAndDedupe() {
        XCTAssertEqual(
            VPNDNSOverrideValidation.failoverServers(["192.0.2.53", "127.0.0.1", "::1", "0.0.0.0", "::", "192.0.2.53", "2001:db8::53", "x"]),
            ["192.0.2.53", "2001:db8::53"]
        )
        for address in ["0.0.0.0", "::", "127.0.0.1", "127.255.0.1", "::1", "::ffff:127.0.0.1"] {
            XCTAssertFalse(VPNDNSOverrideValidation.isTunnelServer(address), address)
        }
    }
}
