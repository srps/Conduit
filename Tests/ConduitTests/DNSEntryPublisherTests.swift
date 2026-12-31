// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ConduitShared
@testable import HelperSupport
@testable import PlatformMac
@testable import ProxyKernel

final class DNSEntryPublisherTests: XCTestCase {
    private let service = "com.cisco.anyconnect"
    private let servers = ["192.0.2.53", "198.51.100.53"]
    private let owner: pid_t = 4_242
    private let port = 5_053
    private let key = DNSEntryPublisher.ownKey
    private let foreignKey: [String: DNSEntryValue] = ["ServerAddresses": .strings(["127.0.0.1"]), "ServerPort": .number(5_300)]
    private var tunnel: DNSEntryTunnel { DNSEntryTunnel(service: service, servers: servers)! }
    private var intent: DNSEntryIntent { DNSEntryIntent(owner: owner, tunnel: tunnel) }

    private final class Rig {
        let store = FakeDNSEntryStore()
        let relay = FakeDNSFailoverRelay()
        var outcomes: [DNSEntryOutcome] = []
        let expiry = DNSEntryExpiry()
        var clock: UInt64 = 1_000_000_000_000
        lazy var publisher = DNSEntryPublisher(
            store: store, relay: relay, now: { [unowned self] in clock }, expiry: expiry
        ) { [unowned self] in
            outcomes.append($0)
        }

        /// The watchdog's check at `seconds` past the rig's clock, off the publisher's loop.
        func expire(after seconds: Double) -> Bool? {
            expiry.expire(now: clock + UInt64(seconds * 1_000_000_000)) { store.removeOwnKey() }
        }

        /// One helper tick, `DNSEntryPublisher.tickSeconds` after the last.
        func tick() {
            clock += UInt64(DNSEntryPublisher.tickSeconds) * 1_000_000_000
            publisher.tick()
        }
    }

    /// A Mac with a full-tunnel VPN up, or without one.
    private func rig(vpn: Bool = true) -> Rig {
        let rig = Rig()
        if vpn { rig.store.connectFullTunnel(service, servers: servers) }
        return rig
    }

    /// Asks for the entry, naming the tunnel when there is one.
    private func asked(_ rig: Rig, vpn: Bool = true) -> Rig {
        XCTAssertEqual(rig.publisher.serve(vpn ? intent : DNSEntryIntent(owner: owner), port: port), [])
        return rig
    }

    private func publishes(_ rig: Rig) -> Int { rig.outcomes.filter { if case .published = $0 { true } else { false } }.count }

    func testTheKeyIsADomainlessSupplementalResolverOnTheDefaultPort() {
        XCTAssertEqual(key, [
            "ServerAddresses": .strings(["127.0.0.1"]),
            "SupplementalMatchDomains": .strings([""]),
            "SupplementalMatchOrders": .numbers([0]),
        ])
    }

    // MARK: - Without a full tunnel

    func testWithoutAVPNOneAskStartsTheRelayAndPublishes() {
        let rig = asked(rig(vpn: false), vpn: false)
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.target, port)
        XCTAssertEqual(rig.relay.servers, [], "no lookup can reach another server")
        XCTAssertEqual(rig.publisher.status(), HelperDNSEntryStatus(published: true))
        XCTAssertEqual(rig.outcomes, [
            .relayStarted(target: port), .asked(DNSEntryIntent(owner: owner)), .published(service: "none"),
        ])
    }

    func testAskingAgainForTheSameIsFree() {
        let rig = asked(rig(vpn: false), vpn: false)
        let (outcomes, probes) = (rig.outcomes, rig.relay.probes)
        _ = asked(rig, vpn: false)
        XCTAssertEqual(rig.outcomes, outcomes)
        XCTAssertEqual(rig.relay.probes, probes)
    }

    func testAForwarderOnAnotherPortIsProbedAgain() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.relay.verdict = .refused
        XCTAssertEqual(rig.publisher.serve(DNSEntryIntent(owner: owner), port: port + 1), [])
        XCTAssertEqual(rig.relay.target, port + 1)
        XCTAssertNil(rig.store.ownKey, "what the old port answered says nothing about the new one")
        XCTAssertEqual(rig.publisher.status().reason, "target_refused")
    }

    /// A slow proxy can keep a lookup waiting for seconds. With no VPN there is nobody else to ask, so that is no reason to take the entry.
    func testWithoutAVPNLookupsConduitLeavesUnansweredKeepTheEntryWhileItAnswersTheProbe() {
        let rig = asked(rig(vpn: false), vpn: false)
        for tick in 1...6 {
            rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: tick * 4, lastUnanswered: true)
            rig.tick()
        }
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .conduit)
        XCTAssertEqual(rig.relay.rechecked, [])
    }

    func testWithoutAVPNAHungForwarderLosesTheEntryAfterThreeTicksAndGetsItBack() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.relay.verdict = .silent
        rig.tick()
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: "none", reason: .targetSilent))
        XCTAssertEqual(rig.relay.mode, .conduit, "and still knows no other server")
        rig.relay.verdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAVPNThatConnectsTakesTheEntryUntilConduitNamesIt() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.store.connectFullTunnel(service, servers: servers)
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey, "the VPN's own DNS stays first")
        XCTAssertEqual(rig.publisher.status().reason, "vpn_changed")
        _ = asked(rig)
        XCTAssertEqual(rig.store.ownKey, key)
        rig.store.clientRemove(service)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key, "and the entry stays when the VPN goes")
        XCTAssertEqual(rig.relay.servers, [], "without the VPN's servers")
    }

    /// Conduit names no tunnel then, and naming none must not match a VPN that lists none it can be asked on.
    func testAVPNWithoutAUsableServerKeepsItsOwnDNSFirst() {
        for listed in [["127.0.0.1"], ["0.0.0.0", "::1"], []] {
            let rig = rig(vpn: false)
            rig.store.connectFullTunnel(service, servers: listed)
            _ = asked(rig, vpn: false)
            XCTAssertNil(rig.store.ownKey, "\(listed)")
            XCTAssertEqual(rig.publisher.status().reason, "vpn_changed", "\(listed)")
        }
    }

    func testServersThatComeWhileConduitLosesLookupsAreTurnedToAtOnce() {
        let rig = asked(rig())
        rig.store.clientRewrite(service, servers: ["127.0.0.1"])
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 4, lastUnanswered: true)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .conduit, "there is no server to turn to")

        rig.store.clientRewrite(service, servers: servers)
        _ = asked(rig)
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .vpn, "the entry's first lookups are not sent to a Conduit that lost the last ones")
    }

    func testLookupsLeftUnansweredBeforeTheVPNCameDoNotCountUnderIt() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 9, lastUnanswered: true)
        rig.publisher.sync()
        rig.store.connectFullTunnel(service, servers: servers)
        _ = asked(rig)
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.rechecked, [])
    }

    func testLookupsLostUnderTheVPNDoNotCountOnceItIsGone() {
        let rig = asked(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 4, lastUnanswered: true)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn)
        let rechecked = rig.relay.rechecked

        rig.store.clientRemove(service)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .conduit, "only the probe counts without a VPN")
        XCTAssertEqual(rig.relay.rechecked, rechecked)
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAPrimaryServiceThatCannotBeReadWithholdsTheEntry() {
        for vpn in [false, true] {
            let rig = asked(rig(vpn: vpn), vpn: vpn)
            rig.store.failsPrimaryRead = true
            rig.publisher.sync()
            XCTAssertNil(rig.store.ownKey, "whether a VPN came is unknown")
            XCTAssertEqual(rig.publisher.status().reason, "network_unreadable")
            XCTAssertEqual(rig.relay.servers, vpn ? servers : [])
            rig.store.failsPrimaryRead = false
            rig.publisher.sync()
            XCTAssertEqual(rig.store.ownKey, key)
        }
    }

    /// Nobody can take the key away, and Conduit is gone or going: its lookups go where they would without it.
    func testWithoutAVPNALingeringKeyIsServedByTheNetworksOwnServersUntilItIsGone() {
        for ends in [{ (rig: Rig) in _ = rig.publisher.stopRelay() }, { [owner] rig in rig.publisher.ownerExited(owner) }] {
            let rig = asked(rig(vpn: false), vpn: false)
            rig.store.networkDNS = ["127.0.0.1", "203.0.113.53"]
            rig.publisher.sync()
            XCTAssertEqual(rig.relay.servers, [], "not while the entry is wanted")
            rig.store.failsRemove = true
            rig.store.closeLeavesKey = true
            ends(rig)
            XCTAssertNotNil(rig.store.ownKey)
            XCTAssertEqual(rig.relay.servers, ["203.0.113.53"])
            XCTAssertEqual(rig.relay.mode, .vpn)
            rig.store.networkDNS = ["203.0.113.54"]
            rig.tick()
            XCTAssertEqual(rig.relay.servers, ["203.0.113.54"], "and follows a change of network")
            rig.store.failsRemove = false
            rig.tick()
            XCTAssertNil(rig.store.ownKey)
            XCTAssertNil(rig.relay.listeningPort)
        }
    }

    /// A key that will not go, with nobody behind the relay but the network's servers.
    private func lingering(_ rig: Rig) -> Rig {
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.ownerExited(owner)
        XCTAssertTrue(rig.publisher.cleanupPending)
        return rig
    }

    func testAnIPv6OnlyNetworksServersAnswerBehindALingeringKey() {
        let rig = rig(vpn: false)
        rig.store.primaryService = nil
        rig.store.networkDNS = ["fe80::1%en0"]
        _ = lingering(asked(rig, vpn: false))
        XCTAssertEqual(rig.relay.servers, ["fe80::1%en0"])
        XCTAssertEqual(rig.relay.mode, .vpn)
    }

    func testServersThatCannotBeReadAgainStayBehindALingeringKey() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.store.networkDNS = ["203.0.113.53"]
        _ = lingering(rig)
        rig.store.failsNetworkServers = true
        rig.tick()
        XCTAssertEqual(rig.relay.servers, ["203.0.113.53"])
        XCTAssertEqual(rig.relay.mode, .vpn)
        XCTAssertEqual(rig.outcomes.last, .failoverServersKept(service: "none", reason: "read failed"))
        rig.store.failsNetworkServers = false
        rig.store.networkDNS = []
        rig.tick()
        XCTAssertEqual(rig.relay.servers, [], "a reading that shows none is no failed one")
    }

    func testTheNetworksServersNeverSeeTheNamesOfAVPNWhoseKeyIsUnreadable() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.store.networkDNS = ["203.0.113.53"]
        _ = lingering(rig)
        rig.store.failsVPNRead = true
        rig.store.connectFullTunnel(service, servers: servers)
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, [])
        rig.store.failsVPNRead = false
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, servers)
        XCTAssertEqual(rig.relay.mode, .vpn)
    }

    func testWithoutAVPNARequestAfterALingeringKeyKnowsOnlyConduitAgain() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.store.networkDNS = ["203.0.113.53"]
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.withdraw(.stopped)
        _ = asked(rig, vpn: false)
        XCTAssertEqual(rig.relay.servers, ["203.0.113.53"])
        rig.store.failsRemove = false
        rig.publisher.sync()
        XCTAssertTrue(rig.publisher.published)
        XCTAssertEqual(rig.relay.servers, [])
        XCTAssertEqual(rig.relay.mode, .conduit)
    }

    // MARK: - Under a full tunnel

    func testAnAskThatNamesTheTunnelPublishesWhileEverythingHolds() {
        let rig = asked(rig())
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .conduit)
        XCTAssertEqual(rig.relay.servers, servers)
        XCTAssertEqual(rig.outcomes, [.relayStarted(target: port), .asked(intent), .published(service: service)])
    }

    func testEachConditionHoldsTheKeyBackWithItsReason() {
        let cases: [(String, DNSEntryReason, (Rig) -> Void)] = [
            ("no VPN key", .vpnChanged, { $0.store.setTunnel(self.service, .init(dns: nil)) }),
            ("other servers", .vpnChanged, { $0.store.clientRewrite(self.service, servers: ["203.0.113.53"]) }),
            ("a split tunnel", .vpnChanged, {
                $0.store.setTunnel(self.service, .init(dns: [
                    "ServerAddresses": .strings(self.servers), "SupplementalMatchDomains": .strings(["corp.example"]),
                ]))
            }),
            ("relay without TCP", .relayStopped, { $0.relay.killTCP() }),
        ]
        for (name, reason, change) in cases {
            let rig = asked(rig())
            change(rig)
            rig.publisher.sync()
            XCTAssertNil(rig.store.ownKey, name)
            XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: reason), name)
            XCTAssertEqual(rig.publisher.status().reason, reason.rawValue, name)
            XCTAssertNotNil(rig.publisher.intent, "\(name): the request stands")
        }
    }

    func testAKeyAlreadyMatchingAfterAnEmptyEntryIsKept() {
        let rig = rig()
        rig.store.setTunnel(service, .init(dns: [
            "ServerAddresses": .strings(servers), "SupplementalMatchDomains": .strings([]),
        ]))
        _ = asked(rig)
        XCTAssertEqual(rig.store.ownKey, key, "an empty SupplementalMatchDomains is no split tunnel")
    }

    func testLoopbackInTheVPNsKeyIsNeverAFailoverTarget() {
        let rig = rig()
        rig.store.connectFullTunnel(service, servers: servers + ["127.0.0.1", "::", servers[0]])
        _ = asked(rig)
        XCTAssertEqual(rig.relay.servers, servers)
        XCTAssertEqual(rig.store.ownKey, key, "the usable servers match the ones named")

        rig.store.clientRewrite(service, servers: ["127.0.0.1", "0.0.0.0"])
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.servers, [])
        XCTAssertNil(rig.store.ownKey, "with no failover target the key goes")
    }

    func testTheKeyComesBackOnceTheVPNRepublishes() {
        let rig = asked(rig())
        rig.store.setTunnel(service, .init(dns: nil))
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey)
        rig.store.connectFullTunnel(service, servers: servers)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAConfigdRestartIsAnsweredByOneRepublish() {
        let rig = asked(rig())
        rig.store.configdRestart()
        XCTAssertNil(rig.store.ownKey)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.outcomes.filter { if case .published = $0 { true } else { false } }.count, 2)
        rig.publisher.sync()
        XCTAssertEqual(rig.outcomes.filter { if case .published = $0 { true } else { false } }.count, 2, "a present key is not written again")
    }

    func testARemovalTheStoreRefusesClosesTheSession() {
        let rig = asked(rig())
        rig.store.failsRemove = true
        rig.publisher.withdraw(.stopped)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.store.sessionsClosed, 1)
        XCTAssertEqual(Array(rig.outcomes.suffix(2)), [
            .removalRefused(service: service), .withdrawn(service: service, reason: .stopped),
        ])
    }

    func testAFailedReadDuringStopStillRemovesThePublishedKey() {
        let rig = asked(rig())
        rig.store.failsRead = true
        rig.publisher.withdraw(.relayStopped)
        XCTAssertNil(rig.store.ownKey, "a failed read is not absence")
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .relayStopped))
    }

    func testARefusedRemovalNobodyCanConfirmStaysPendingUntilAReadShowsTheKeyGone() {
        let rig = asked(rig())
        rig.store.failsRead = true
        rig.store.failsRemove = true
        rig.publisher.withdraw(.relayStopped)
        XCTAssertEqual(rig.store.sessionsClosed, 1)
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertTrue(rig.publisher.wantsTicks, "the pending cleanup keeps the ticks going without a request")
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
        let rig = asked(rig())
        XCTAssertEqual(rig.relay.mode, .conduit)
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.store.clientRewrite(service, servers: ["192.0.2.99"])
        rig.publisher.sync()
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.relay.mode, .vpn, "the key that should be gone sends its lookups where they would go without it")
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "an answered probe does not move it back while the key lingers")
        _ = rig.publisher.relayOnly(port: port)
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.store.failsRemove = false
        rig.tick()
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertNil(rig.store.ownKey)
    }

    func testAnUnreadableVPNKeyKeepsTheLastServersButNotTheKey() {
        let rig = asked(rig())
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
        let rig = asked(rig())
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.withdraw(.relayStopped)
        XCTAssertTrue(rig.publisher.cleanupPending)
        rig.store.failsVPNRead = true
        rig.tick()
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertEqual(rig.relay.servers, servers, "the lingering key still has the VPN's servers behind it")
        XCTAssertEqual(rig.relay.mode, .vpn)
    }

    func testAKeyAClosedSessionStillHoldsIsRemovedOnTheNextTickAndNothingIsPublishedMeanwhile() {
        let rig = asked(rig())
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.withdraw(.stopped)
        XCTAssertTrue(rig.publisher.cleanupPending)
        XCTAssertNotNil(rig.store.ownKey)
        _ = asked(rig)
        XCTAssertFalse(rig.publisher.published, "no publish over a key awaiting cleanup")
        rig.store.failsRemove = false
        rig.tick()
        XCTAssertFalse(rig.publisher.cleanupPending)
        XCTAssertTrue(rig.publisher.published, "the request publishes once the old key is gone")
    }

    func testAKeyThisSessionDidNotAddIsACollisionAndIsLeftAlone() {
        let rig = rig()
        let foreign = foreignKey
        rig.store.placeForeignKey(foreign)
        _ = asked(rig)
        XCTAssertFalse(rig.publisher.published)
        XCTAssertEqual(rig.outcomes.last, .publishCollision(service: service))
        XCTAssertEqual(rig.store.ownKey, foreign, "someone else's key survives the request")

        rig.tick()
        rig.publisher.withdraw(.stopped)
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, foreign, "and the tick, the withdrawal and the sync after it")
        XCTAssertFalse(rig.outcomes.contains { if case .withdrawn = $0 { true } else { false } })

        rig.store.endSession()
        _ = asked(rig)
        XCTAssertEqual(rig.store.ownKey, key, "once the path is free the entry is published")
    }

    func testAPublishTheStoreRefusesIsReportedAndRetriedOnTheNextSync() {
        let rig = rig()
        rig.store.failsPublish = true
        _ = asked(rig)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .publishFailed(service: service))
        XCTAssertTrue(rig.outcomes.last!.isFailure)
        XCTAssertEqual(rig.publisher.status().reason, "publish_failed")
        rig.store.failsPublish = false
        rig.publisher.sync()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testTheOwnersExitEndsTheEntryAndTheRelay() {
        for vpn in [false, true] {
            let rig = asked(rig(vpn: vpn), vpn: vpn)
            rig.publisher.ownerExited(owner + 1)
            XCTAssertNotNil(rig.store.ownKey, "another pid's exit changes nothing")
            rig.publisher.ownerExited(owner)
            XCTAssertNil(rig.store.ownKey)
            XCTAssertNil(rig.publisher.intent)
            XCTAssertNil(rig.relay.listeningPort, "who still asks 127.0.0.1 is refused at once")
            XCTAssertEqual(rig.outcomes.last, .withdrawn(service: vpn ? service : "none", reason: .ownerExited))
            XCTAssertFalse(rig.publisher.wantsTicks)
        }
    }

    func testTheOwnersExitKeepsTheRelayWhileTheStoreRefusesToRemoveTheKey() {
        let rig = asked(rig())
        rig.store.failsRemove = true
        rig.store.closeLeavesKey = true
        rig.publisher.ownerExited(owner)
        XCTAssertNotNil(rig.relay.listeningPort, "the key still names the relay")
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.store.failsRemove = false
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.relay.listeningPort)
    }

    func testTwoRefusedTicksWithdrawAndAnAnswerBringsItBack() {
        let rig = asked(rig())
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
        let rig = asked(rig())
        rig.relay.verdict = .silent
        rig.tick()
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        rig.tick()
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
    }

    func testAnAlternatingStreakWithdrawsOnceNothingWasConfirmedForTheBound() {
        let rig = asked(rig())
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
        let rig = asked(rig())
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
        let rig = asked(rig())
        rig.clock += 31 * 1_000_000_000
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey, "no tick ran, and the last answer is 31 s old")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetUnverified))
    }

    func testAKeyGonePastTheBoundIsNotRepublishedOnAnOldAnswer() {
        let rig = asked(rig())
        rig.clock += 31 * 1_000_000_000
        rig.store.configdRestart()
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey, "the cached probe is too old to publish on")
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "an answered probe confirms it again")
    }

    func testTheWatchdogRemovesTheKeyAtTheBoundWhileTheLoopIsHeld() {
        let rig = asked(rig())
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
        let rig = asked(rig())
        XCTAssertEqual(rig.expire(after: 30), true)
        let foreign = foreignKey
        rig.store.placeForeignKey(foreign)
        rig.clock += 30 * 1_000_000_000
        rig.publisher.withdraw(.stopped)
        XCTAssertEqual(rig.store.ownKey, foreign, "the loop's next step knows the watchdog took its key")
        XCTAssertFalse(rig.publisher.published)
        XCTAssertEqual(rig.outcomes.filter { if case .withdrawn = $0 { true } else { false } },
                       [.withdrawn(service: service, reason: .targetUnverified)])
    }

    /// The own key's reads, with the watchdog's wake run on its own thread right after the first one.
    private final class WatchdogAfterRead: DNSEntryStore, @unchecked Sendable {
        let store: FakeDNSEntryStore
        var afterOwnKeyRead: (() -> Void)?

        init(_ store: FakeDNSEntryStore) { self.store = store }

        func dns(service: String) -> DNSEntryVPNRead { store.dns(service: service) }
        func primary() -> DNSEntryPrimary { store.primary() }
        func networkServers() -> DNSEntryNetworkServers { store.networkServers() }
        func publishOwnKey(_ value: [String: DNSEntryValue]) -> DNSEntryPublishResult { store.publishOwnKey(value) }
        func removeOwnKey() -> Bool { store.removeOwnKey() }
        func closeSession() { store.closeSession() }

        func ownKeyState() -> DNSEntryKeyState {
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
        let fake = FakeDNSEntryStore()
        fake.connectFullTunnel(service, servers: servers)
        let store = WatchdogAfterRead(fake)
        let relay = FakeDNSFailoverRelay()
        let expiry = DNSEntryExpiry()
        let clock = Box<UInt64>(1_000_000_000_000)
        let publisher = DNSEntryPublisher(store: store, relay: relay, now: { clock.value }, expiry: expiry) { _ in }
        XCTAssertEqual(publisher.serve(intent, port: port), [])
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
        let rig = asked(rig())
        rig.store.failsRemove = true
        XCTAssertEqual(rig.expire(after: 30), false)
        XCTAssertEqual(rig.store.ownKey, key)
        rig.store.failsRemove = false
        XCTAssertEqual(rig.expire(after: 30.25), true, "still due, with no loop step in between")
        XCTAssertNil(rig.store.ownKey)
    }

    func testEachConfirmedTickMovesTheDeadline() {
        let rig = asked(rig())
        rig.tick()
        XCTAssertNil(rig.expire(after: 25), "35 s after the request, 25 s after the last answer")
        XCTAssertEqual(rig.expire(after: 30), true)
    }

    func testAnAnswerWithinTheBoundRestartsIt() {
        let rig = asked(rig())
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
        let rig = asked(rig())
        rig.tick()
        XCTAssertEqual(rig.relay.socketRenewals, 0)
        rig.store.primaryService = "other-service"
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.socketRenewals, 1)
        rig.publisher.sync()
        XCTAssertEqual(rig.relay.socketRenewals, 1, "only a change renews them")
    }

    func testATCPFailureAloneFailsTheTick() {
        let rig = asked(rig())
        rig.relay.tcpVerdict = .silent
        for _ in 0..<3 { rig.tick() }
        XCTAssertNil(rig.store.ownKey, "both halves must answer")
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
        XCTAssertTrue(rig.outcomes.contains { $0.logLine.contains("udp=answered tcp=silent") })
    }

    func testAProbeAnswerCannotHideAForwarderThatDropsEveryRealQuery() {
        let rig = asked(rig())
        for tick in 1...3 {
            rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: tick * 4, lastUnanswered: true)
            rig.tick()
        }
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .targetSilent))
        XCTAssertTrue(rig.outcomes.contains(.queriesUnanswered(service: service, transport: .udp, unanswered: 4, recheck: .silent)))
    }

    func testOnceRealQueriesGoUnansweredOnlyAnAnswerToOneEndsIt() {
        let rig = asked(rig())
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
        _ = asked(rig)
        XCTAssertEqual(rig.relay.mode, .vpn, "asking again does not send the lookups back either")

        rig.relay.recheckVerdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "Conduit answered the question it had dropped")
        XCTAssertEqual(rig.relay.mode, .conduit)
        rig.tick()
        XCTAssertEqual(rig.relay.rechecked, Array(repeating: .udp, count: 5), "no recheck once real queries are known to be answered")
    }

    func testAskingAgainDoesNotEndTheFailure() {
        let rig = asked(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 4, lastUnanswered: true)
        rig.tick()
        rig.publisher.withdraw(.stopped)
        _ = asked(rig)
        XCTAssertNil(rig.store.ownKey, "the new request's probe is screened the same way")
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 1, unanswered: 4, lastUnanswered: false)
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "a real query Conduit answered ends it")
    }

    func testAQueryLostBetweenTicksIsSeenByTheNextTickAndTheOneAfterIt() {
        let rig = asked(rig())
        rig.tick()
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 0, unanswered: 1, lastUnanswered: true)
        _ = asked(rig)
        XCTAssertEqual(rig.relay.rechecked, [], "asking for the same again probes nothing")
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key, "one tick of three")
        XCTAssertEqual(rig.relay.mode, .vpn, "but the relay stops sending lookups to a Conduit that drops them")
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn)
        XCTAssertEqual(rig.relay.rechecked, [.udp, .udp])
    }

    func testSomeUnansweredQueriesBesideAnsweredOnesAreProgress() {
        let rig = asked(rig())
        for tick in 1...4 {
            rig.relay.progress[.udp] = DNSFailoverProgress(answered: tick * 10, unanswered: tick, lastUnanswered: false)
            rig.tick()
        }
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testAnswersBeforeTheLastDroppedQueryDoNotEndTheFailure() {
        let rig = asked(rig())
        rig.relay.progress[.udp] = DNSFailoverProgress(answered: 10, unanswered: 1, lastUnanswered: true)
        rig.tick()
        XCTAssertEqual(rig.relay.mode, .vpn, "Conduit answered, then dropped the latest one")
        XCTAssertEqual(rig.relay.rechecked, [.udp])
    }

    func testUDPAnswersDoNotEndATCPFailureAndOnlyATCPRecheckDoes() {
        let rig = asked(rig())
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

    func testARequestWhoseProbeFailsWaitsForAnAnsweredTick() {
        let rig = rig()
        rig.relay.verdict = .refused
        _ = asked(rig)
        XCTAssertNil(rig.store.ownKey)
        XCTAssertEqual(rig.publisher.status().reason, "target_refused")
        rig.relay.verdict = .answered
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testANewOwnerIsProbedForItself() {
        let rig = asked(rig(vpn: false), vpn: false)
        rig.relay.verdict = .refused
        _ = rig.publisher.serve(DNSEntryIntent(owner: owner + 1), port: port)
        XCTAssertNil(rig.store.ownKey, "what the last owner's forwarder answered says nothing about this one")
    }

    func testARelayHalfThatCameBackWaitsForTheNextProbe() {
        let rig = asked(rig())
        rig.relay.killTCP()
        rig.publisher.sync()
        XCTAssertNil(rig.store.ownKey)
        rig.publisher.restartDeadRelayHalves()
        XCTAssertEqual(rig.relay.mode, .vpn)
        rig.tick()
        XCTAssertEqual(rig.store.ownKey, key)
        XCTAssertEqual(rig.relay.mode, .conduit)
    }

    func testTheRelayAloneHasNoEntryAndServesConduit() {
        let rig = asked(rig(vpn: false), vpn: false)
        XCTAssertEqual(rig.publisher.relayOnly(port: port), [])
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.publisher.intent)
        XCTAssertEqual(rig.relay.target, port)
        XCTAssertEqual(rig.relay.mode, .conduit)
    }

    func testAStopWithdrawsAndStopsTheRelay() {
        let rig = asked(rig())
        XCTAssertTrue(rig.publisher.stopRelay())
        XCTAssertNil(rig.store.ownKey)
        XCTAssertNil(rig.publisher.intent)
        XCTAssertNil(rig.relay.listeningPort)
        XCTAssertEqual(rig.publisher.status(), HelperDNSEntryStatus(published: false, reason: "stopped"))
        XCTAssertEqual(rig.outcomes.last, .withdrawn(service: service, reason: .relayStopped))
        let count = rig.outcomes.count
        rig.publisher.withdraw(.stopped)
        XCTAssertEqual(rig.outcomes.count, count, "nothing published, nothing withdrawn")
    }

    func testWithoutARequestAKeyThisSessionDidNotAddIsLeftAlone() {
        let rig = rig()
        rig.store.placeForeignKey(key)
        rig.publisher.sync()
        rig.publisher.withdraw(.stopped)
        XCTAssertEqual(rig.store.ownKey, key)
    }

    func testOutcomeLinesNameNoServerAddress() {
        let rig = asked(rig())
        rig.relay.verdict = .silent
        for _ in 0..<3 { rig.tick() }
        rig.store.failsRemove = true
        _ = rig.store.publishOwnKey(key)
        rig.publisher.withdraw(.stopped)
        for outcome in rig.outcomes {
            XCTAssertFalse(outcome.logLine.contains("192.0.2"), outcome.logLine)
            XCTAssertTrue(outcome.logLine.hasPrefix("dns-entry "), outcome.logLine)
        }
    }

    func testFailoverServersFilterAndDedupe() {
        XCTAssertEqual(
            DNSEntryValidation.failoverServers(["192.0.2.53", "127.0.0.1", "::1", "0.0.0.0", "::", "192.0.2.53", "2001:db8::53", "x"]),
            ["192.0.2.53", "2001:db8::53"]
        )
        for address in ["0.0.0.0", "::", "127.0.0.1", "127.255.0.1", "::1", "::ffff:127.0.0.1"] {
            XCTAssertFalse(DNSEntryValidation.isTunnelServer(address), address)
        }
    }
}
