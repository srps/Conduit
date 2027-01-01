// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// Conduit's own lookup of its proxies' names (decision 0085), over a real forwarder and loopback DNS servers.
final class ProxyAddressLookupTests: XCTestCase {
    private static let proxy = "proxy.corp.example"
    private static let server = "192.0.2.53"
    private static let proxyIP = "198.51.100.10"
    private static let publicIP = "203.0.113.7"
    private static let ruleIP = "198.51.100.66"

    private let system = FakeSystemNameRules()
    private let events = NIOLockedValueBox<[RuntimeEvent]>([])
    private let table = NIOLockedValueBox(SplitDNSTable.empty)
    private let trust = NIOLockedValueBox(NetworkTrustState.none)
    private let clock = NIOLockedValueBox<TimeInterval>(0)
    private var forwarder: LocalDNSForwarder?
    private var stops: [() async -> Void] = []

    override func tearDown() async throws {
        await forwarder?.stop()
        forwarder = nil
        for stop in stops { await stop() }
        stops = []
        try await super.tearDown()
    }

    // MARK: - Who answers

    func testWhileOffAProxysNameIsAskedOfMacOSAndWhileOnItNeverIs() async throws {
        let doh = try await dohProvider(silent: true)
        let lookup = try await start(doh: doh, active: false)
        // Every Mac's hosts file lists this name, and the rules this test gives the lookup do not.
        let resolver = AddressFamilyAwareResolver(group: MultiThreadedEventLoopGroup.singleton, proxyAddresses: lookup)
        let fromMacOS = try await resolver.initiateAQuery(host: "broadcasthost", port: 80).get()
        XCTAssertEqual(fromMacOS.compactMap(\.ipAddress), ["255.255.255.255"])

        lookup.use(forwarder)
        do {
            let found = try await resolver.initiateAQuery(host: "broadcasthost", port: 80).get()
            XCTFail("macOS answered a proxy's name: \(found)")
        } catch let error as AddressFamilyAwareResolver.ResolutionError {
            XCTAssertEqual(error.host, "broadcasthost")
        }
        let literal = try await resolver.initiateAQuery(host: "192.0.2.9", port: 80).get()
        XCTAssertEqual(literal.compactMap(\.ipAddress), ["192.0.2.9"], "an address needs no lookup")
    }

    func testTheHostsFileAnswersBeforeEveryRule() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        useTable([Self.server], manual: true)
        system.set(hosts: [Self.proxy: ["192.0.2.77", "2001:db8::77"]])
        let lookup = try await start(endpoints: [Self.server: corp.port])
        let v4 = try await lookup.addresses(of: "Proxy.Corp.Example.", family: AF_INET)
        let v6 = try await lookup.addresses(of: Self.proxy, family: AF_INET6)
        XCTAssertEqual(v4, ["192.0.2.77"])
        XCTAssertEqual(v6, ["2001:db8::77"])
        XCTAssertEqual(corp.totalQueries, 0)
    }

    func testTheLongestRuleWinsAndConduitsOwnComesFirstForOneDomain() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        let other = try await dns("corp.example", Self.ruleIP)
        useTable([Self.server], manual: true)
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule("corp.example", other.port)])
        let lookup = try await start(endpoints: [Self.server: corp.port])
        let same = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(same, [Self.proxyIP])

        system.set(rules: [rule("corp.example", other.port), rule("proxy.corp.example", other.port)])
        let longer = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(longer, [Self.ruleIP], "a changed rule also drops the kept answer")
    }

    // MARK: - Other tools' rules

    func testARuleOnAnUntrustedNetworkIsSkippedAndFollowedOnceTheNetworkIsTrusted() async throws {
        let hostile = try await dns("corp.example", Self.ruleIP)
        let doh = try await dohProvider(silent: true)
        system.set(paths: ["127.0.0.1": .network(interface: "lo0", isPrimary: true)])
        system.set(rules: [rule("corp.example", hostile.port)])
        let lookup = try await start(doh: doh)
        await assertFails(lookup, .noAnswer)
        XCTAssertEqual(hostile.totalQueries, 0, "the server of a skipped rule is not even asked")
        XCTAssertEqual(details("dns.proxy_host_rule_skipped"), ["domain=corp.example reason=untrusted_network suppressed=0"])
        XCTAssertEqual(details("dns.proxy_host_lookup_failed"), ["name=\(Self.proxy) reason=no_answer suppressed=0"])

        trust.withLockedValue { $0 = Self.office(servers: []) }
        let trusted = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(trusted, [Self.ruleIP])
    }

    func testARuleOnAnotherInterfaceIsSkippedEvenWhenTheNetworkIsTrusted() async throws {
        let other = try await dns("corp.example", Self.ruleIP)
        trust.withLockedValue { $0 = Self.office(servers: []) }
        system.set(paths: ["127.0.0.1": .network(interface: "lo0", isPrimary: false)])
        system.set(rules: [rule("corp.example", other.port)])
        let lookup = try await start(doh: try await dohProvider(silent: true))
        await assertFails(lookup, .noAnswer)
        XCTAssertEqual(other.totalQueries, 0)
        XCTAssertEqual(details("dns.proxy_host_rule_skipped"), ["domain=corp.example reason=other_network suppressed=0"])
    }

    func testARuleBehindATunnelIsAskedThroughThatTunnelOnly() async throws {
        let tunnel = try await dns("corp.example", Self.ruleIP)
        let doh = try await dohProvider()
        // `lo0` stands in for the tunnel that reaches the server.
        system.set(paths: ["127.0.0.1": .tunnel(interface: "lo0")])
        system.set(rules: [rule("corp.example", tunnel.port)])
        let lookup = try await start(doh: doh)
        let through = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(through, [Self.ruleIP])

        forwarder?.resetUpstreamTransports(reason: "test")
        system.set(paths: ["127.0.0.1": .tunnel(interface: "utun250")])
        await assertFails(lookup, .noAnswer)
        XCTAssertEqual(tunnel.totalQueries, 1, "with the tunnel gone the query leaves through nothing else")
        XCTAssertEqual(doh.requestCount(), 0, "and a silent rule is not replaced by another source")
    }

    func testARulePointingAtConduitIsIgnoredWithoutAnEvent() async throws {
        let doh = try await dohProvider()
        system.set(paths: ["127.0.0.1": .thisMac])
        let lookup = try await start(doh: doh)
        system.set(rules: [rule("corp.example", try XCTUnwrap(forwarder?.listeningPort)), rule("example", 53)])
        let found = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(found, [Self.publicIP])
        XCTAssertEqual(details("dns.proxy_host_rule_skipped"), [])
    }

    /// The proxy's server knows only that the name is an alias. The alias is asked for by its own rule.
    func testAnAliasWithoutItsAddressIsFollowed() async throws {
        let corp = try await scriptedServer([
            Self.proxy: ["alias:gateway.other.example"], "loop.corp.example": ["alias:loop.corp.example"],
            "gone.corp.example": ["alias:gone.other.example"],
        ])
        let other = try await scriptedServer(["gateway.other.example": ["alias:node.other.example"], "node.other.example": [Self.ruleIP]])
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule("corp.example", corp), rule("other.example", other)])
        let lookup = try await start()
        let v4 = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        let v6 = try await lookup.addresses(of: Self.proxy, family: AF_INET6)
        XCTAssertEqual(v4, [Self.ruleIP])
        XCTAssertEqual(v6, [])
        await assertFails(lookup, .noAnswer, name: "loop.corp.example")
        await assertFails(lookup, .unknownName, name: "gone.corp.example")
    }

    func testAServerThatFailsIsFollowedByTheNextOneOfItsRule() async throws {
        let lookup = try await start(doh: try await dohProvider())
        system.set(paths: ["127.0.0.1": .thisMac])
        func server(_ failure: UInt8?, _ names: [String: [String]] = [Self.proxy: [Self.ruleIP]]) async throws -> SystemNameRule.Server {
            let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelInitializer { $0.pipeline.addHandler(ScriptedDNS(names: names, truncated: false, delay: .zero, failure: failure)) }
                .bind(host: "127.0.0.1", port: 0).get()
            stops.append { await channel.closeForTest() }
            return .init(address: "127.0.0.1", port: try XCTUnwrap(channel.localAddress?.port))
        }
        let servfail = try await server(2), refused = try await server(5), unknown = try await server(nil, [:]), works = try await server(nil)
        func find(_ servers: [SystemNameRule.Server]) async throws -> [String] {
            system.set(rules: [SystemNameRule(domain: "corp.example", servers: servers)])
            return try await lookup.addresses(of: Self.proxy, family: AF_INET)
        }
        let found = try await find([servfail, refused, works])
        XCTAssertEqual(found, [Self.ruleIP])
        for (servers, reason) in [([servfail, refused], ProxyAddressLookup.Failure.noAnswer), ([unknown, works], .unknownName)] {
            do {
                _ = try await find(servers)
                XCTFail("found an address")
            } catch { XCTAssertEqual(error as? ProxyAddressLookup.Failure, reason) }
        }
    }

    /// Another tool can listen where Conduit does, on another loopback address.
    func testAnotherToolsServerOnConduitsPortIsNotTakenForConduit() async throws {
        let lookup = try await start(doh: try await dohProvider())
        let forwarder = try XCTUnwrap(forwarder), port = try XCTUnwrap(forwarder.listeningPort)
        XCTAssertTrue(forwarder.isOwnEndpoint("127.0.0.1", port: port))
        XCTAssertTrue(forwarder.isOwnEndpoint("127.0.0.1", port: 53))
        XCTAssertFalse(forwarder.isOwnEndpoint("::1", port: port))
        XCTAssertFalse(forwarder.isOwnEndpoint("127.0.0.2", port: port))
        let other = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(ScriptedDNS(names: [Self.proxy: [Self.ruleIP]], truncated: false, delay: .zero)) }
            .bind(host: "::1", port: port).get()
        stops.append { await other.closeForTest() }
        system.set(paths: ["::1": .thisMac])
        system.set(rules: [SystemNameRule(domain: "corp.example", servers: [.init(address: "::1", port: port)])])
        let found = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(found, [Self.ruleIP])
    }

    // MARK: - The forwarder

    func testAnUntrustedNetworksServerIsNeverAskedAndATrustedOneIs() async throws {
        let network = try await dns("corp.example", Self.proxyIP)
        trust.withLockedValue { $0 = NetworkTrustState(network: NetworkFingerprint(servers: [Self.server], domains: []), match: nil) }
        let lookup = try await start(doh: try await dohProvider(silent: true), endpoints: [Self.server: network.port])
        await assertFails(lookup, .noAnswer)
        XCTAssertEqual(network.totalQueries, 0)

        trust.withLockedValue { $0 = Self.office(servers: [Self.server]) }
        let found = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(found, [Self.proxyIP])
    }

    func testDNSOverHTTPSGoesDirectAndNeverThroughTheLocalProxy() async throws {
        let doh = try await dohProvider()
        let localProxy = try await dohProvider(silent: true)
        let port = localProxy.port
        let lookup = try await start(doh: doh, localProxyPort: { port })
        let found = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(found, [Self.publicIP])
        XCTAssertEqual(localProxy.requestCount(), 0, "through the local proxy the lookup would wait for the proxy it looks up")
    }

    func testANameWithoutDotsGetsTheTunnelsDomainsOrATrustedNetworksAndNoOthers() async throws {
        let corp = try await dns("de.corp.example", Self.proxyIP)
        table.withLockedValue { $0 = SplitDNSTable(manual: [], detected: [
            SplitDNSRule(domain: "other.example", servers: [Self.server], origins: [.detected(interface: "utun4")]),
            SplitDNSRule(domain: "de.corp.example", servers: [Self.server], origins: [.detected(interface: "utun4")]),
        ]) }
        let lookup = try await start(doh: try await dohProvider(silent: true), endpoints: [Self.server: corp.port])
        let onTunnel = try await lookup.addresses(of: "proxy", family: AF_INET)
        XCTAssertEqual(onTunnel, [Self.proxyIP])
        XCTAssertEqual(corp.queryCount("proxy.other.example"), 1)

        table.withLockedValue { $0 = .empty }
        trust.withLockedValue { $0 = NetworkTrustState(
            network: NetworkFingerprint(servers: [Self.server], domains: ["de.corp.example"]), match: nil
        ) }
        let before = corp.totalQueries
        await assertFails(lookup, .noAnswer, name: "proxy")
        XCTAssertEqual(corp.totalQueries, before)
        trust.withLockedValue { $0 = Self.office(servers: [Self.server]) }
        let onNetwork = try await lookup.addresses(of: "proxy", family: AF_INET)
        XCTAssertEqual(onNetwork, [Self.proxyIP])
    }

    func testWithTheForwarderStoppedALookupFailsAndDoesNotAskMacOS() async throws {
        let lookup = try await start()
        await forwarder?.stop()
        await assertFails(lookup, .forwarderStopped, name: "broadcasthost")
    }

    // MARK: - What is kept

    func testLookupsAtTheSameTimeShareOneQueryAndTheAnswerIsKeptForAMinuteAtMost() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        useTable([Self.server], manual: true)
        let lookup = try await start(endpoints: [Self.server: corp.port])
        try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0..<20 { group.addTask { try await lookup.addresses(of: Self.proxy, family: AF_INET) } }
            for try await found in group { XCTAssertEqual(found, [Self.proxyIP]) }
        }
        XCTAssertEqual(corp.totalQueries, 1)
        clock.withLockedValue { $0 = 61 }
        _ = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(corp.totalQueries, 2)
    }

    func testAResetDropsWhatIsKept() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        useTable([Self.server], manual: true)
        let lookup = try await start(endpoints: [Self.server: corp.port])
        _ = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        forwarder?.resetUpstreamTransports(reason: "network_change")
        _ = try await lookup.addresses(of: Self.proxy, family: AF_INET)
        XCTAssertEqual(corp.totalQueries, 2)
    }

    /// A "no such name" from before a VPN connects does not stop the first attempt once the VPN's servers are in use.
    func testANameThatDoesNotExistIsAskedAgainEachTime() async throws {
        let unknowing = try await dns("elsewhere.example", Self.proxyIP)
        useTable([Self.server], manual: true)
        let lookup = try await start(endpoints: [Self.server: unknowing.port])
        await assertFails(lookup, .unknownName)
        await assertFails(lookup, .unknownName)
        XCTAssertEqual(unknowing.queryCount(Self.proxy), 2)
    }

    /// A lookup that began before the switch went off belongs to nobody afterwards, also once it is on again.
    func testALookupInFlightWhenItIsSwitchedOffGivesNothing() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        let quiet = try await silentServer()
        useTable([Self.server], manual: true)
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule(Self.proxy, quiet)])
        let lookup = try await start(endpoints: [Self.server: corp.port])
        let first = Task { try await lookup.addresses(of: Self.proxy, family: AF_INET, within: .milliseconds(400)) }
        try await Task.sleep(for: .milliseconds(100))
        lookup.use(nil)
        do {
            _ = try await first.value
            XCTFail("a lookup answered after the switch went off")
        } catch { XCTAssertEqual(error as? ProxyAddressLookup.Failure, .forwarderStopped) }
    }

    func testSilentServersHoldALookupNoLongerThanItsLimit() async throws {
        let quiet = try await silentServer()
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: (0..<3).map { _ in rule("corp.example", quiet) })
        let lookup = try await start(limit: .milliseconds(300))
        let began = ContinuousClock.now
        await assertFails(lookup, .noAnswer)
        XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(1500), "three servers would take 6 s")
    }

    /// The forwarder's own attempts end with the lookup's limit too, whichever step they are at.
    func testASilentForwarderHoldsALookupNoLongerThanItsLimit() async throws {
        let quiet = try await silentServer()
        for asksInternally in [true, false] {
            if asksInternally { useTable([Self.server], manual: true) } else { table.withLockedValue { $0 = .empty } }
            let lookup = try await start(
                doh: try await dohProvider(silent: true), endpoints: [Self.server: quiet], patience: .seconds(5), limit: .milliseconds(300)
            )
            let began = ContinuousClock.now
            await assertFails(lookup, .noAnswer)
            XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(2000), "one attempt would take 5 s")
            await forwarder?.stop()
        }
    }

    /// A caller in a hurry neither waits for a shared lookup past its own limit nor ends it for the others.
    func testEachCallerOfASharedLookupWaitsForItsOwnLimit() async throws {
        let port = try await scriptedServer([Self.proxy: [Self.proxyIP]], delay: .milliseconds(800))
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule("corp.example", port)])
        let lookup = try await start()
        for hurriedStarts in [true, false] {
            let began = ContinuousClock.now
            let hurried = { @Sendable in
                do {
                    _ = try await lookup.addresses(of: Self.proxy, family: AF_INET, within: .milliseconds(200))
                    XCTFail("the answer takes 800 ms")
                } catch { XCTAssertEqual(error as? ProxyAddressLookup.Failure, .noAnswer) }
                XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(700))
            }
            let patient = { @Sendable in
                let found = try await lookup.addresses(of: Self.proxy, family: AF_INET)
                XCTAssertEqual(found, [Self.proxyIP])
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { if hurriedStarts { await hurried() } else { try await patient() } }
                try await Task.sleep(for: .milliseconds(50))
                group.addTask { if hurriedStarts { try await patient() } else { await hurried() } }
                try await group.waitForAll()
            }
            forwarder?.resetUpstreamTransports(reason: "test")
        }
    }

    func testAVPNsSearchDomainsComeBeforeTheDomainsItClaims() async throws {
        let corp = try await dns("de.corp.example", Self.proxyIP)
        table.withLockedValue { $0 = SplitDNSTable(manual: [], detected: [
            SplitDNSRule(domain: "corp.example", servers: [Self.server], origins: [.detected(interface: "utun4")]),
        ]) }
        system.set(tunnelSearchDomains: ["de.corp.example"])
        let lookup = try await start(endpoints: [Self.server: corp.port])
        let found = try await lookup.addresses(of: "proxy", family: AF_INET)
        XCTAssertEqual(found, [Self.proxyIP])
        XCTAssertEqual(corp.queryCount("proxy.corp.example"), 0)
    }

    /// With `dns.followVPNResolvers` off the table holds nothing of the VPN's, and its rule and search domain still find the proxy.
    func testAVPNsSearchDomainsHoldWhileItsServersAreNotFollowed() async throws {
        let corp = try await dns("corp.example", Self.proxyIP)
        system.set(paths: ["127.0.0.1": .tunnel(interface: "lo0")])
        system.set(rules: [rule("corp.example", corp.port)])
        system.set(tunnelSearchDomains: ["corp.example"])
        let lookup = try await start(doh: try await dohProvider(silent: true))
        let found = try await lookup.addresses(of: "proxy", family: AF_INET)
        XCTAssertEqual(found, [Self.proxyIP])
    }

    /// A name without an address of either family is not the proxy's; one with an address of the other family is.
    func testASearchGoesOnPastANameWithoutAnAddressForBothFamilies() async throws {
        let port = try await scriptedServer(["proxy.b.example": ["2001:db8::9"], "proxy.a.example": []])
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule("a.example", port), rule("b.example", port)])
        system.set(tunnelSearchDomains: ["a.example", "b.example"])
        table.withLockedValue { $0 = SplitDNSTable(manual: [], detected: [
            SplitDNSRule(domain: "claimed.example", servers: [Self.server], origins: [.detected(interface: "utun4")]),
        ]) }
        let lookup = try await start()
        let v6 = try await lookup.addresses(of: "proxy", family: AF_INET6)
        let v4 = try await lookup.addresses(of: "proxy", family: AF_INET)
        XCTAssertEqual(v6, ["2001:db8::9"])
        XCTAssertEqual(v4, [])
        await assertFails(lookup, .noAddress, name: "proxy.a.example")
        XCTAssertEqual(details("dns.proxy_host_lookup_failed"), ["name=proxy.a.example reason=no_address suppressed=0"])
    }

    func testAnAnswerCutOffBeforeTheFirstAddressIsNoAnswer() async throws {
        let port = try await scriptedServer([Self.proxy: []], truncated: true)
        system.set(paths: ["127.0.0.1": .thisMac])
        system.set(rules: [rule("corp.example", port)])
        await assertFails(try await start(), .noAnswer)
    }

    // MARK: - Messages

    func testAddressesComeFromTheAnswerSectionWithItsLowestTTL() throws {
        let query = DNSWireFormat.buildQuery(domain: "a.example")
        var reply = query
        reply[2] = 0x81; reply[3] = 0x80; reply[7] = 3
        let cname: [UInt8] = [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 20, 0, 2, 0xC0, 12]
        let first: [UInt8] = [0xC0, 12, 0, 1, 0, 1, 0, 0, 1, 0, 0, 4, 192, 0, 2, 1]
        let second: [UInt8] = [0xC0, 12, 0, 1, 0, 1, 0, 0, 1, 0, 0, 4, 192, 0, 2, 2]
        reply += cname + first + second
        let found = DNSWireFormat.addresses(in: reply, family: AF_INET)
        XCTAssertEqual(found.addresses, ["192.0.2.1", "192.0.2.2"])
        XCTAssertEqual(found.ttl, 20)
        XCTAssertEqual(DNSWireFormat.addresses(in: reply, family: AF_INET6).addresses, [])
        XCTAssertEqual(DNSWireFormat.addresses(in: Array(reply.dropLast(3)), family: AF_INET).addresses, ["192.0.2.1"])
    }

    // MARK: - Fixture

    private static func office(servers: [String]) -> NetworkTrustState {
        NetworkTrustState(
            network: NetworkFingerprint(servers: servers, domains: ["de.corp.example"]),
            match: SourcedTrustedNetwork(TrustedNetwork(name: "Office LAN", dnsServers: ["192.0.2.53"]), source: .user)
        )
    }

    private func rule(_ domain: String, _ port: Int) -> SystemNameRule {
        SystemNameRule(domain: domain, servers: [.init(address: "127.0.0.1", port: port)])
    }

    private func useTable(_ servers: [String], manual: Bool) {
        table.withLockedValue { $0 = SplitDNSTable(manual: [DomainDNSEntry(domain: "corp.example", servers: servers)], detected: []) }
    }

    private func start(
        doh: AnsweringDoHProvider? = nil, endpoints: [String: Int] = [:], active: Bool = true,
        localProxyPort: @escaping @Sendable () -> Int? = { nil }, patience: TimeAmount? = nil,
        limit: TimeAmount = ProxyAddressLookup.budget
    ) async throws -> ProxyAddressLookup {
        var config = ProxyConfig.testFixture()
        config.upstreams = [UpstreamProxy(name: "Corp", host: Self.proxy, port: 8080, priority: 0)]
        config.dohProviders = ["http://127.0.0.1:\(doh?.port ?? 9)/dns-query"]
        config.localHost = "127.0.0.1"
        let frozen = config
        var tuning = SplitDNSProbe.tuning(endpoints)
        tuning.internalDomainTimeout = .milliseconds(300)
        tuning.internalAttemptTimeout = .milliseconds(300)
        tuning.dohRequestTimeout = 0.5
        if let patience {
            tuning.internalDomainTimeout = patience
            tuning.internalAttemptTimeout = patience
            tuning.dohRequestTimeout = Double(patience.nanoseconds) / 1e9
        }
        let events = events, table = table, trust = trust, clock = clock
        let forwarder = LocalDNSForwarder(
            group: MultiThreadedEventLoopGroup.singleton, logger: RecordingLogSink(minLevel: .debug), configProvider: { frozen },
            splitDNSProvider: { table.withLockedValue { $0 } }, networkResolverProvider: { trust.withLockedValue { $0 } },
            proxyHostsProvider: { ProxyHostNames(names: [Self.proxy]) }, localProxyPort: localProxyPort, tuning: tuning,
            eventSink: { event in events.withLockedValue { $0.append(event) } }
        )
        self.forwarder = forwarder
        try await forwarder.start(host: "127.0.0.1", port: 0)
        let lookup = ProxyAddressLookup(
            system: system, logger: RecordingLogSink(minLevel: .debug),
            eventSink: { event in events.withLockedValue { $0.append(event) } },
            now: { Date(timeIntervalSince1970: 1_800_000_000 + clock.withLockedValue { $0 }) },
            limit: limit
        )
        if active { lookup.use(forwarder) }
        return lookup
    }

    private func assertFails(
        _ lookup: ProxyAddressLookup, _ expected: ProxyAddressLookup.Failure, name: String = ProxyAddressLookupTests.proxy,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let found = try await lookup.addresses(of: name, family: AF_INET)
            XCTFail("found \(found)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ProxyAddressLookup.Failure, expected, file: file, line: line)
        }
    }

    private func dns(_ domain: String, _ ip: String) async throws -> FakeSplitDNSServer {
        let server = try await FakeSplitDNSServer.start(domain: domain, ip: ip)
        stops.append { await server.stop() }
        return server
    }

    private func silentServer() async throws -> Int {
        let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        stops.append { await channel.closeForTest() }
        return try XCTUnwrap(channel.localAddress?.port)
    }

    /// Answers each name with its addresses of the family asked for, and NXDOMAIN for any other name.
    private func scriptedServer(_ names: [String: [String]], truncated: Bool = false, delay: TimeAmount = .zero) async throws -> Int {
        let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(ScriptedDNS(names: names, truncated: truncated, delay: delay)) }
            .bind(host: "127.0.0.1", port: 0).get()
        stops.append { await channel.closeForTest() }
        return try XCTUnwrap(channel.localAddress?.port)
    }

    private final class ScriptedDNS: ChannelInboundHandler, Sendable {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>
        typealias OutboundOut = AddressedEnvelope<ByteBuffer>
        private let names: [String: [String]]
        private let truncated: Bool
        private let delay: TimeAmount
        private let failure: UInt8?

        init(names: [String: [String]], truncated: Bool, delay: TimeAmount, failure: UInt8? = nil) {
            self.failure = failure
            self.delay = delay
            self.names = names
            self.truncated = truncated
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let envelope = unwrapInboundIn(data)
            var reply = Array(envelope.data.readableBytesView)
            let type = reply[reply.count - 3]
            let listed = names[DNSWireFormat.extractDomainName(from: reply).lowercased()]
            let wanted = (listed ?? []).filter { !$0.hasPrefix("alias:") && $0.contains(":") == (type == 28) }
            reply[2] = truncated ? 0x83 : 0x81
            reply[3] = 0x80 | (failure ?? (listed == nil ? 3 : 0))
            reply[7] = UInt8(wanted.count)
            for alias in (listed ?? []) where alias.hasPrefix("alias:") {
                let target = Array(DNSWireFormat.buildQuery(domain: String(alias.dropFirst(6))).dropFirst(12).dropLast(4))
                reply[7] += 1
                reply += [0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 30, 0, UInt8(target.count)] + target
            }
            for address in wanted where !address.hasPrefix("alias:") {
                var storage = in6_addr()
                let isIPv6 = inet_pton(AF_INET6, address, &storage) == 1
                if !isIPv6 { inet_pton(AF_INET, address, &storage) }
                let bytes = withUnsafeBytes(of: &storage) { Array($0.prefix(isIPv6 ? 16 : 4)) }
                reply += [0xC0, 12, 0, type, 0, 1, 0, 0, 0, 30, 0, UInt8(bytes.count)] + bytes
            }
            let channel = context.channel
            let answer = AddressedEnvelope(remoteAddress: envelope.remoteAddress, data: ByteBuffer(bytes: reply))
            context.eventLoop.scheduleTask(in: delay) { channel.writeAndFlush(answer, promise: nil) }
        }
    }

    private func dohProvider(silent: Bool = false) async throws -> AnsweringDoHProvider {
        let provider = try await AnsweringDoHProvider.start(group: MultiThreadedEventLoopGroup.singleton, ip: Self.publicIP, silent: silent)
        stops.append { await provider.channel.closeForTest() }
        return provider
    }

    private func details(_ name: String) -> [String] {
        events.withLockedValue { $0 }.filter { $0.event == name }.compactMap(\.detail)
    }
}
