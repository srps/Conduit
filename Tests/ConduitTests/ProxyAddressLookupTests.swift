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
        localProxyPort: @escaping @Sendable () -> Int? = { nil }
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
            now: { Date(timeIntervalSince1970: 1_800_000_000 + clock.withLockedValue { $0 }) }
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

    private func dohProvider(silent: Bool = false) async throws -> AnsweringDoHProvider {
        let provider = try await AnsweringDoHProvider.start(group: MultiThreadedEventLoopGroup.singleton, ip: Self.publicIP, silent: silent)
        stops.append { await provider.channel.closeForTest() }
        return provider
    }

    private func details(_ name: String) -> [String] {
        events.withLockedValue { $0 }.filter { $0.event == name }.compactMap(\.detail)
    }
}
