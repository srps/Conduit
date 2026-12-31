// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import XCTest
@testable import ProxyKernel

final class DNSForwarderNetworkResolverTests: XCTestCase {
    private static let networkServer = "192.0.2.1"
    private static let publicIP = "198.51.100.7"
    private static let networkIP = "203.0.113.40"

    private var forwarder: LocalDNSForwarder?
    private var stops: [() async -> Void] = []
    private let events = NIOLockedValueBox<[RuntimeEvent]>([])
    private let recoveries = NIOLockedValueBox<[DNSResolutionRecovery]>([])
    private let networkServers = NIOLockedValueBox<[String]>([networkServer])
    private let trustedMatch = NIOLockedValueBox<SourcedTrustedNetwork?>(nil)
    /// The profile's `TrustedNetworkDNSFirstAfterWake`, nil when it is silent.
    private let managedDNSFirst = NIOLockedValueBox<Bool?>(nil)
    /// How far the forwarder's recovery-window clock has moved past the real one.
    private let clockAdvance = NIOLockedValueBox<TimeAmount>(.zero)
    private static let officeNetwork = NetworkFingerprint(servers: [networkServer], domains: ["corp.example"])
    private static let office = SourcedTrustedNetwork(
        TrustedNetwork(name: "Office LAN", dnsServers: [networkServer], domains: ["corp.example"]), source: .user
    )

    override func tearDown() async throws {
        await forwarder?.stop()
        forwarder = nil
        for stop in stops { await stop() }
        stops = []
        try await super.tearDown()
    }

    func testDoHAnsweringMeansTheNetworkServerIsNeverAsked() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port)

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP)
        XCTAssertEqual(network.totalQueries, 0, "DoH answered, so the network's server is not asked")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0)
        XCTAssertEqual(forwarder?.metricCounts?.networkResolverFallbacks, 0)
        XCTAssertEqual(recoveries.withLockedValue { $0 }, [], "the path answered from its first lookup")
    }

    func testDoHSilentWithNoTableServerAsksTheNetworkServerOnce() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port)

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.networkIP, "the network's server answers what DoH did not")
        XCTAssertEqual(network.queryCount("www.example.com"), 1, "one attempt")
        XCTAssertGreaterThan(doh.requestCount(), 0, "DoH was asked first")
        XCTAssertEqual(
            events(named: "dns.network_resolver_fallback").compactMap(\.detail),
            ["name=www.example.com servers=1 outcome=answered suppressed=0"],
            "the event names a count, never the address"
        )
        XCTAssertEqual(forwarder?.metricCounts?.networkResolverFallbacks, 1)
        XCTAssertEqual(
            recoveries.withLockedValue { $0 }, [DNSResolutionRecovery(unansweredBefore: 0, viaNetworkResolver: true)],
            "the first answer only the network server gave is a recovery"
        )

        let cached = try await SplitDNSProbe.resolve("www.example.com", port: port, txID: 0x5D01)
        XCTAssertEqual(cached, Self.networkIP)
        XCTAssertEqual(network.queryCount("www.example.com"), 1, "a public answer is cached like any other")
        XCTAssertEqual(recoveries.withLockedValue { $0 }.count, 1, "once per path")
    }

    func testAnEntryThatNamesNoServerFallsBackToTheNetworkServer() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            entries: [DomainDNSEntry(domain: "corp.example", servers: [])]
        )

        let answer = try await SplitDNSProbe.resolve("pac.corp.example", port: port)
        XCTAssertEqual(answer, Self.networkIP)
        XCTAssertEqual(network.queryCount("pac.corp.example"), 1)
    }

    func testATableServerMeansTheNetworkServerIsNeverAsked() async throws {
        let network = try await networkDNS(answering: true)
        let internalServer = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: internalServer.port,
            entries: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.80"])]
        )

        _ = try await SplitDNSProbe.resolve("www.example.com", port: port)
        _ = try await SplitDNSProbe.resolve("host.corp.example", port: port, txID: 0x5D02)

        XCTAssertGreaterThan(internalServer.received, 0, "the entry's server was asked")
        XCTAssertEqual(network.totalQueries, 0, "the table had a server, so the network's is never asked")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0)
    }

    func testPushedServersInUseMeanTheNetworkServerIsNeverAsked() async throws {
        let network = try await networkDNS(answering: true)
        let tunnel = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let table = SplitDNSTable(
            manual: [DomainDNSEntry(domain: "intra.example", servers: [])],
            detected: [SplitDNSRule(domain: "corp.example", servers: ["10.0.0.53"], origins: [.detected(interface: "utun4")])]
        )
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: tunnel.port, table: table
        )

        let replies = [
            try await SplitDNSProbe.resolve("portal.intra.example", port: port),
            try await SplitDNSProbe.resolve("www.example.com", port: port, txID: 0x5D03),
        ]

        XCTAssertEqual(replies, [nil, nil])
        XCTAssertEqual(network.totalQueries, 0, "never while a VPN's pushed servers are in use")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0)
    }

    func testPushedServersThatComeIntoUseWhileDoHIsHeldMeanTheNetworkServerIsNotAsked() async throws {
        let network = try await networkDNS(answering: true)
        let tunnel = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let live = NIOLockedValueBox(SplitDNSTable(manual: [], detected: []))
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: tunnel.port,
            splitDNS: { live.withLockedValue { $0 } }
        )
        let pushed = SplitDNSTable(
            manual: [],
            detected: [SplitDNSRule(domain: "corp.example", servers: ["192.0.2.80"], origins: [.detected(interface: "utun4")])]
        )
        let switched = Task {
            for _ in 0..<500 where doh.requestCount() == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            live.withLockedValue { $0 = pushed }
        }

        let reply = try await rawReply("www.example.com", port: port)
        try await switched.value

        XCTAssertGreaterThan(doh.requestCount(), 0)
        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL")
        XCTAssertEqual(network.totalQueries, 0, "the table in use at fallback time has pushed servers")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0)
    }

    func testAProxyOrPACHostIsNeverAskedOfTheNetworkServer() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: { config in
            config.upstreams = [UpstreamProxy(name: "Corp", host: "Proxy.Corp.Example.", port: 8080, priority: 0)]
            config.routing.pacURL = "http://pac.corp.example/proxy.pac"
        })

        for name in ["proxy.corp.example", "pac.corp.example"] {
            let reply = try await rawReply(name, port: port)
            XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL for \(name), never the network's unauthenticated answer")
            XCTAssertEqual(network.queryCount(name), 0)
        }
        let other = try await SplitDNSProbe.resolve("www.example.com", port: port)
        XCTAssertEqual(other, Self.networkIP, "other names still fall back")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").compactMap(\.detail), [
            "name=proxy.corp.example servers=1 outcome=proxy_host suppressed=0",
            "name=www.example.com servers=1 outcome=answered suppressed=0",
        ], "one event per outcome per minute")
    }

    /// A stub resolver appends a search domain to a relative name, and a hostile network sets that domain.
    func testASearchExpandedProxyOrPACHostIsNeverAskedOfTheNetworkServer() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            proxyHosts: { ProxyHostNames(names: ["pac-proxy"]) },
            configure: { config in
                config.upstreams = [
                    UpstreamProxy(name: "Short", host: "Proxy", port: 8080, priority: 0),
                    UpstreamProxy(name: "Relative", host: "gw.corp", port: 8080, priority: 1),
                ]
                config.routing.pacURL = "http://wpad/proxy.pac"
            }
        )

        for name in ["proxy.lan", "PROXY.hostile.example", "gw.corp.lan", "wpad.lan", "pac-proxy.hostile.example"] {
            let reply = try await rawReply(name, port: port)
            XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL for \(name), never the network's unauthenticated answer")
        }
        XCTAssertEqual(network.totalQueries, 0, "no expansion of a protected name reaches the network's server")
        for name in ["proxyserver.lan", "gw.corporate.lan", "www.proxy.lan"] {
            let answer = try await SplitDNSProbe.resolve(name, port: port)
            XCTAssertEqual(answer, Self.networkIP, "\(name) only resembles a protected name, so it still falls back")
        }
    }

    func testAPACLearnedProxyHostIsNeverAskedOfTheNetworkServer() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            proxyHosts: { ProxyHostNames(names: ["pac-proxy.corp.example"]) }
        )

        let reply = try await rawReply("pac-proxy.corp.example", port: port)

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL, never the network's unauthenticated answer")
        XCTAssertEqual(network.queryCount("pac-proxy.corp.example"), 0)
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").compactMap(\.detail), [
            "name=pac-proxy.corp.example servers=1 outcome=proxy_host suppressed=0",
        ])
    }

    func testACachedNetworkAnswerIsNotReusedOnceItsNameIsAPACProxy() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let learned = PACProxyHosts()
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            proxyHosts: { ProxyHostNames(names: learned.current) }
        )

        let before = try await SplitDNSProbe.resolve("pac-proxy.corp.example", port: port)
        XCTAssertEqual(before, Self.networkIP, "an ordinary name: the network server answers and it is cached")
        learned.record(host: "pac-proxy.corp.example")

        let reply = try await rawReply("pac-proxy.corp.example", port: port)

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "the cached network answer is not reused for a proxy host")
        XCTAssertEqual(network.queryCount("pac-proxy.corp.example"), 1, "nor is the network server asked again")
        let plain = try await SplitDNSProbe.resolve("www.example.com", port: port)
        let cachedPlain = try await SplitDNSProbe.resolve("www.example.com", port: port, txID: 0x5D02)
        XCTAssertEqual([plain, cachedPlain], [Self.networkIP, Self.networkIP])
        XCTAssertEqual(network.queryCount("www.example.com"), 1, "other names still use the cached network answer")
    }

    // MARK: - Trusted networks (decision 0058)

    private func corpConfig(_ config: inout ProxyConfig) {
        config.upstreams = [UpstreamProxy(name: "Corp", host: "proxy.corp.example", port: 8080, priority: 0)]
        config.routing.pacURL = "http://pac.corp.example/proxy.pac"
    }

    func testOnATrustedNetworkAProxyOrPACHostIsAskedOfTheNetworkServerFirstAndNeverDoH() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: corpConfig)

        for name in ["proxy.corp.example", "pac.corp.example"] {
            let answer = try await SplitDNSProbe.resolve(name, port: port)
            XCTAssertEqual(answer, Self.networkIP, "\(name) is answered by the trusted network's server")
            XCTAssertEqual(network.queryCount(name), 1)
        }
        XCTAssertEqual(doh.requestCount(), 0, "DoH is never asked for a proxy's or the PAC's name on a trusted network")
        XCTAssertEqual(events(named: "dns.proxy_host_via_trusted_network").compactMap(\.detail), [
            "name=proxy.corp.example network=Office_LAN servers=1 outcome=answered suppressed=0",
        ], "one event per outcome per minute, with a count and the entry's name, never an address")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0)

        _ = try await SplitDNSProbe.resolve("proxy.corp.example", port: port, txID: 0x5D21)
        XCTAssertEqual(network.queryCount("proxy.corp.example"), 2, "an answer from the network's server is not cached")
    }

    func testTheSameNameOnAnUntrustedNetworkIsStillRefused() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: corpConfig)

        let reply = try await rawReply("proxy.corp.example", port: port)

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL: decision 0050 item 8 holds")
        XCTAssertEqual(network.totalQueries, 0)
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").compactMap(\.detail), [
            "name=proxy.corp.example servers=1 outcome=proxy_host suppressed=0",
        ])
        XCTAssertEqual(events(named: "dns.proxy_host_via_trusted_network").count, 0)
    }

    // MARK: - Trust prompt (decision 0058 item 11)

    private func promptHooks(
        _ eligibility: TrustSuggestionEligibility, reports: NIOLockedValueBox<[TrustSuggestionTestResult]>
    ) -> (TrustSuggestionHooks, NIOLockedValueBox<TrustSuggestionGate>) {
        let gate = NIOLockedValueBox(TrustSuggestionGate(generation: 7))
        gate.withLockedValue { $0.eligibility = eligibility }
        let hooks = TrustSuggestionHooks(
            claim: { name in gate.withLockedValue { $0.claim(for: name) } },
            report: { generation, result in
                XCTAssertEqual(generation, 7)
                reports.withLockedValue { $0.append(result) }
            }
        )
        return (hooks, gate)
    }

    private func settle(_ reports: NIOLockedValueBox<[TrustSuggestionTestResult]>, count: Int) async throws {
        for _ in 0..<300 where reports.withLockedValue({ $0.count }) < count {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testARefusedProxyHostSendsOneTestQueryAndItsAnswerReachesNoClientAndNoCache() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let (hooks, _) = promptHooks(.eligible(network: Self.officeNetwork, vouched: false), reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: network.port, trustSuggestion: hooks, configure: corpConfig)

        let first = try await rawReply("proxy.corp.example", port: port)
        try await settle(reports, count: 1)
        XCTAssertEqual(first.map(DNSWireFormat.extractRCode), 2, "the client is refused, as decision 0050 item 8 says")
        XCTAssertNil(first.flatMap(DNSWireFormat.firstIPv4Answer), "the test's answer never reaches the client")
        XCTAssertEqual(reports.withLockedValue { $0 }, [.knows])
        XCTAssertEqual(network.queryCount("proxy.corp.example"), 1, "one test query to the network's server")

        for txID: UInt16 in [0x5D30, 0x5D31] {
            let again = try await rawReply("proxy.corp.example", port: port, txID: txID)
            XCTAssertEqual(again.map(DNSWireFormat.extractRCode), 2, "still refused: the test answer was not cached")
            XCTAssertNil(again.flatMap(DNSWireFormat.firstIPv4Answer))
        }
        let pac = try await rawReply("pac.corp.example", port: port)
        XCTAssertEqual(pac.map(DNSWireFormat.extractRCode), 2)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(network.totalQueries, 1, "never a second test in the same network change")
        XCTAssertEqual(reports.withLockedValue { $0 }, [.knows])
    }

    func testANetworkNamingNoDomainOfTheProxiesIsNeverAskedAndIsReportedOnce() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let home = NetworkFingerprint(servers: [Self.networkServer], domains: [])
        let (hooks, gate) = promptHooks(.eligible(network: home, vouched: false), reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: network.port, trustSuggestion: hooks, configure: corpConfig)

        _ = try await rawReply("proxy.corp.example", port: port)
        _ = try await rawReply("pac.corp.example", port: port, txID: 0x5D50)
        try await settle(reports, count: 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reports.withLockedValue { $0 }, [.unrelated])
        XCTAssertEqual(network.totalQueries, 0, "the proxies' names never reach a network that is not the organization's")
        XCTAssertFalse(gate.withLockedValue { $0.claimed }, "the claim stays free for this network change")
    }

    func testCiscosEntryVouchesForANetworkWhoseDomainIsNotTheProxies() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let site = NetworkFingerprint(servers: [Self.networkServer], domains: ["site.example"])
        let (hooks, _) = promptHooks(.eligible(network: site, vouched: true), reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: network.port, trustSuggestion: hooks, configure: corpConfig)

        _ = try await rawReply("proxy.corp.example", port: port)
        try await settle(reports, count: 1)
        XCTAssertEqual(reports.withLockedValue { $0 }, [.knows])
        XCTAssertEqual(network.queryCount("proxy.corp.example"), 1)
    }

    func testAServerThatDoesNotAnswerReportsNoAnswer() async throws {
        let silent = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let (hooks, _) = promptHooks(.eligible(network: Self.officeNetwork, vouched: false), reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: silent.port, trustSuggestion: hooks, configure: corpConfig)

        _ = try await rawReply("proxy.corp.example", port: port)
        try await settle(reports, count: 1)
        XCTAssertEqual(reports.withLockedValue { $0 }, [.noAnswer])
        XCTAssertEqual(silent.received, 1)
    }

    func testASuppressedNetworkIsNeverAskedAndIsReportedOnce() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let (hooks, _) = promptHooks(.suppressed, reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: network.port, trustSuggestion: hooks, configure: corpConfig)

        _ = try await rawReply("proxy.corp.example", port: port)
        _ = try await rawReply("proxy.corp.example", port: port, txID: 0x5D40)
        try await settle(reports, count: 1)
        XCTAssertEqual(reports.withLockedValue { $0 }, [.suppressed])
        XCTAssertEqual(network.totalQueries, 0)
    }

    func testAPublicNameNeverTriggersATest() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let reports = NIOLockedValueBox<[TrustSuggestionTestResult]>([])
        let (hooks, gate) = promptHooks(.eligible(network: Self.officeNetwork, vouched: false), reports: reports)
        let port = try await start(dohPort: doh.port, networkPort: network.port, trustSuggestion: hooks, configure: corpConfig)

        _ = try await SplitDNSProbe.resolve("www.example.com", port: port)
        XCTAssertFalse(gate.withLockedValue { $0.claimed }, "only a refused credential host claims the test")
        XCTAssertEqual(reports.withLockedValue { $0 }, [])
    }

    func testPushedServersInUseKeepDecision0051OnATrustedNetwork() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let tunnel = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let table = SplitDNSTable(
            manual: [],
            detected: [SplitDNSRule(domain: "de.corp.example", servers: ["10.0.0.53"], origins: [.detected(interface: "utun4")])]
        )
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: tunnel.port, table: table,
            proxyHosts: { ProxyHostNames(names: ["proxy.corp.example"]) }, configure: corpConfig
        )

        let reply = try await rawReply("proxy.corp.example", port: port)

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "the tunnel's servers are silent")
        XCTAssertGreaterThan(tunnel.received, 0, "the pushed servers are asked (decision 0051)")
        XCTAssertEqual(network.totalQueries, 0, "the trusted network's server is not asked while a tunnel's servers are in use")
        XCTAssertEqual(events(named: "dns.proxy_host_via_tunnel").count, 1)
        XCTAssertEqual(events(named: "dns.proxy_host_via_trusted_network").count, 0)
    }

    func testAPublicNameOnATrustedNetworkKeepsDoHFirst() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: corpConfig)

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP, "DoH answers a name that is not a credential host")
        XCTAssertEqual(network.totalQueries, 0)
    }

    func testASearchExpandedProxyHostOnATrustedNetworkIsAskedOfTheNetworkServer() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: { config in
            config.upstreams = [UpstreamProxy(name: "Short", host: "proxy", port: 8080, priority: 0)]
        })

        let answer = try await SplitDNSProbe.resolve("proxy.corp.example", port: port)

        XCTAssertEqual(answer, Self.networkIP, "the expansion the system resolver asks for is a credential host too")
        XCTAssertEqual(network.queryCount("proxy.corp.example"), 1)
        XCTAssertEqual(doh.requestCount(), 0)
    }

    func testACachedNetworkAnswerIsNotReusedOnATrustedNetworkOnceItsNameIsAPACProxy() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let learned = PACProxyHosts()
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            proxyHosts: { ProxyHostNames(names: learned.current) }
        )

        let before = try await SplitDNSProbe.resolve("pac-proxy.corp.example", port: port)
        XCTAssertEqual(before, Self.networkIP, "an ordinary name: DoH first, then the 0050 fallback, cached")
        XCTAssertGreaterThan(doh.requestCount(), 0)
        learned.record(host: "pac-proxy.corp.example")

        let after = try await SplitDNSProbe.resolve("pac-proxy.corp.example", port: port, txID: 0x5D22)

        XCTAssertEqual(after, Self.networkIP)
        XCTAssertEqual(network.queryCount("pac-proxy.corp.example"), 2, "the credential host is asked afresh, not served from the cache")
        XCTAssertEqual(events(named: "dns.proxy_host_via_trusted_network").count, 1)
    }

    func testBothSilentAnswerServfailInsideTheRelayWindow() async throws {
        let network = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port,
            dohRequestTimeout: DoHSessionFactory.requestTimeout, networkResolverTimeout: DNSForwarderTuning().networkResolverTimeout
        )

        let asked = ContinuousClock.now
        let reply = try await rawReply("www.example.com", port: port)
        let elapsed = ContinuousClock.now - asked

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2, "SERVFAIL")
        XCTAssertLessThan(elapsed, .seconds(DNSFailoverRelay.queryLifetimeSeconds), "inside the relay's pending window")
        XCTAssertEqual(network.received, 1)
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").compactMap(\.detail), [
            "name=www.example.com servers=1 outcome=silent suppressed=0",
        ])
    }

    func testNoAttemptIsMadeThatWouldNotFitTheRelayWindow() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, networkResolverTimeout: .seconds(1), lookupWindow: .milliseconds(500)
        )

        let reply = try await rawReply("www.example.com", port: port)

        XCTAssertEqual(reply.map(DNSWireFormat.extractRCode), 2)
        XCTAssertEqual(network.totalQueries, 0, "an attempt that cannot finish inside the window is not made")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").compactMap(\.detail), [
            "name=www.example.com servers=1 outcome=not_asked suppressed=0",
        ])
        XCTAssertEqual(forwarder?.metricCounts?.networkResolverFallbacks, 0)
    }

    func testASilentNetworkServerOpensItsCircuitUnderItsLabel() async throws {
        let network = try await silentServer()
        let doh = try await dohProvider(silent: true)
        let port = try await start(dohPort: doh.port, networkPort: network.port)

        for index in 0..<InternalServerHealthThreshold.silences {
            _ = try await rawReply("name-\(index).example", port: port, txID: 0x5E00 + UInt16(index))
        }

        let opened = events(named: "dns.internal_server_circuit_opened").compactMap(\.detail)
        XCTAssertEqual(opened, ["server=network-resolver silences=3 suppressed=0"], "no address in the event")
        let fallbacks = events(named: "dns.network_resolver_fallback").compactMap(\.detail)
        XCTAssertEqual(fallbacks, ["name=name-0.example servers=1 outcome=silent suppressed=0"], "the rest are held back")
    }

    func testAnAnswerBeforeAnyFailureLeavesThePathWatched() async throws {
        let network = try await networkDNS(answering: true)
        let corp = try await FakeSplitDNSServer.start(domain: "corp.example", ip: "10.1.2.3")
        stops.append { await corp.stop() }
        let doh = try await dohProvider(silent: true)
        networkServers.withLockedValue { $0 = [] }
        let table = NIOLockedValueBox(SplitDNSTable(manual: [DomainDNSEntry(domain: "corp.example", servers: ["192.0.2.9"])], detected: []))
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: corp.port,
            splitDNS: { table.withLockedValue { $0 } }
        )

        let corpAnswer = try await SplitDNSProbe.resolve("host.corp.example", port: port)
        XCTAssertEqual(corpAnswer, "10.1.2.3")
        XCTAssertEqual(recoveries.withLockedValue { $0 }, [], "nothing failed, nothing recovered")
        table.withLockedValue { $0 = SplitDNSTable(manual: [], detected: []) }
        let unanswered = try await rawReply("first.example", port: port)
        XCTAssertEqual(unanswered.map(DNSWireFormat.extractRCode), 2)

        networkServers.withLockedValue { $0 = [Self.networkServer] }
        let second = try await SplitDNSProbe.resolve("second.example", port: port, txID: 0x5D06)
        XCTAssertEqual(second, Self.networkIP)
        XCTAssertEqual(
            recoveries.withLockedValue { $0 }, [DNSResolutionRecovery(unansweredBefore: 1, viaNetworkResolver: true)],
            "an outage after a clean answer on the same path is still recovered from"
        )
    }

    func testNoNetworkServerMeansSERVFAILAndTheFirstAnswerAfterReportsTheRecovery() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: true)
        networkServers.withLockedValue { $0 = [] }
        let port = try await start(dohPort: doh.port, networkPort: network.port)

        let unanswered = try await rawReply("first.example", port: port)
        XCTAssertEqual(unanswered.map(DNSWireFormat.extractRCode), 2)
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0, "nothing to ask, nothing to report")
        XCTAssertEqual(recoveries.withLockedValue { $0 }, [])

        networkServers.withLockedValue { $0 = [Self.networkServer] }
        let second = try await SplitDNSProbe.resolve("second.example", port: port, txID: 0x5D04)
        XCTAssertEqual(second, Self.networkIP)
        XCTAssertEqual(recoveries.withLockedValue { $0 }, [DNSResolutionRecovery(unansweredBefore: 1, viaNetworkResolver: true)])

        forwarder?.resetUpstreamTransports(reason: "network_change")
        let third = try await SplitDNSProbe.resolve("third.example", port: port, txID: 0x5D05)
        XCTAssertEqual(third, Self.networkIP)
        XCTAssertEqual(recoveries.withLockedValue { $0 }.count, 2, "a reset begins a new path, watched again")
    }

    // MARK: - Trusted network's DNS first after a wake (decision 0058 item 12)

    private func dnsFirstOn(_ config: inout ProxyConfig) {
        corpConfig(&config)
        config.dns.trustedNetworkDNSFirstAfterWake = true
    }

    func testWithinTheWindowAfterAWakeAPublicNameIsAskedOfTheTrustedNetworkFirstAndNotDoH() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.networkIP, "the trusted network's server answers first")
        XCTAssertEqual(network.queryCount("www.example.com"), 1)
        XCTAssertEqual(doh.requestCount(), 0, "DoH is not asked when the network answers")
        XCTAssertEqual(events(named: "dns.network_first_after_wake").compactMap(\.detail), [
            "name=www.example.com network=Office_LAN servers=1 outcome=answered suppressed=0",
        ], "a count and the entry's name, never an address")
        XCTAssertEqual(events(named: "dns.network_resolver_fallback").count, 0, "not a decision 0050 fallback")

        let cached = try await SplitDNSProbe.resolve("www.example.com", port: port, txID: 0x5D31)
        XCTAssertEqual(cached, Self.networkIP)
        XCTAssertEqual(network.queryCount("www.example.com"), 1, "cached as the network fallback's answer is")
    }

    func testANetworkChangeOpensTheWindowButAVPNConnectingDoesNot() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)

        forwarder?.resetUpstreamTransports(reason: "vpn_connected")
        let before = try await SplitDNSProbe.resolve("one.example", port: port)
        XCTAssertEqual(before, Self.publicIP, "a VPN connecting is not a wake or a network change")
        XCTAssertEqual(network.totalQueries, 0)

        forwarder?.resetUpstreamTransports(reason: "network_change")
        let after = try await SplitDNSProbe.resolve("two.example", port: port, txID: 0x5D32)
        XCTAssertEqual(after, Self.networkIP)
    }

    func testOutsideTheWindowAPublicNameKeepsDoHFirst() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)

        let beforeAnyWake = try await SplitDNSProbe.resolve("one.example", port: port)
        XCTAssertEqual(beforeAnyWake, Self.publicIP, "no wake yet, no window")

        forwarder?.resetUpstreamTransports(reason: "system_wake")
        clockAdvance.withLockedValue { $0 = .seconds(31) }
        let afterTheWindow = try await SplitDNSProbe.resolve("two.example", port: port, txID: 0x5D33)

        XCTAssertEqual(afterTheWindow, Self.publicIP, "30 s after the wake DoH is first again")
        XCTAssertEqual(network.totalQueries, 0)
        XCTAssertEqual(events(named: "dns.network_first_after_wake").count, 0)
    }

    func testWithTheOptionOffAWakeKeepsDoHFirst() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: corpConfig)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP)
        XCTAssertEqual(network.totalQueries, 0, "off by default")
        XCTAssertEqual(events(named: "dns.network_first_after_wake").count, 0)
    }

    func testTheProfileOverridesTheSettingEitherWay() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        managedDNSFirst.withLockedValue { $0 = false }
        let forcedOff = try await SplitDNSProbe.resolve("one.example", port: port)
        XCTAssertEqual(forcedOff, Self.publicIP, "the profile turns it off over the setting")
        XCTAssertEqual(network.totalQueries, 0)

        managedDNSFirst.withLockedValue { $0 = true }
        let forcedOn = try await SplitDNSProbe.resolve("two.example", port: port, txID: 0x5D34)
        XCTAssertEqual(forcedOn, Self.networkIP)
    }

    func testOnAnUntrustedNetworkAWakeKeepsDoHFirst() async throws {
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP)
        XCTAssertEqual(network.totalQueries, 0, "only a trusted network's DNS is asked first")
    }

    func testPushedServersInUseMeanTheTrustedNetworkIsNotAskedFirst() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let tunnel = try await silentServer()
        let doh = try await dohProvider(silent: false)
        let table = SplitDNSTable(
            manual: [],
            detected: [SplitDNSRule(domain: "de.corp.example", servers: ["10.0.0.53"], origins: [.detected(interface: "utun4")])]
        )
        let port = try await start(
            dohPort: doh.port, networkPort: network.port, internalPort: tunnel.port, table: table, configure: dnsFirstOn
        )
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP)
        XCTAssertEqual(network.totalQueries, 0, "never while a tunnel's servers are in use")
        XCTAssertEqual(events(named: "dns.network_first_after_wake").count, 0)
    }

    func testASilentTrustedNetworkFallsThroughToDoH() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await silentServer()
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("www.example.com", port: port)

        XCTAssertEqual(answer, Self.publicIP, "DoH answers what the network did not")
        XCTAssertEqual(network.received, 1, "asked once, first")
        XCTAssertGreaterThan(doh.requestCount(), 0)
        XCTAssertEqual(events(named: "dns.network_first_after_wake").compactMap(\.detail), [
            "name=www.example.com network=Office_LAN servers=1 outcome=silent suppressed=0",
        ])
    }

    func testAProxyHostWithinTheWindowStillTakesTheTrustedNetworkRoute() async throws {
        trustedMatch.withLockedValue { $0 = Self.office }
        let network = try await networkDNS(answering: true)
        let doh = try await dohProvider(silent: false)
        let port = try await start(dohPort: doh.port, networkPort: network.port, configure: dnsFirstOn)
        forwarder?.resetUpstreamTransports(reason: "system_wake")

        let answer = try await SplitDNSProbe.resolve("proxy.corp.example", port: port)

        XCTAssertEqual(answer, Self.networkIP)
        XCTAssertEqual(doh.requestCount(), 0)
        XCTAssertEqual(events(named: "dns.proxy_host_via_trusted_network").count, 1, "decision 0058's own route")
        XCTAssertEqual(events(named: "dns.network_first_after_wake").count, 0)
    }

    private enum InternalServerHealthThreshold {
        static let silences = 3
    }

    private func start(
        dohPort: Int,
        networkPort: Int,
        internalPort: Int = 9,
        entries: [DomainDNSEntry] = [],
        table: SplitDNSTable? = nil,
        splitDNS: (@Sendable () -> SplitDNSTable)? = nil,
        dohRequestTimeout: TimeInterval = 0.3,
        networkResolverTimeout: TimeAmount = .milliseconds(300),
        lookupWindow: TimeAmount? = nil,
        proxyHosts: (@Sendable () -> ProxyHostNames)? = nil,
        trustSuggestion: TrustSuggestionHooks? = nil,
        configure: (inout ProxyConfig) -> Void = { _ in }
    ) async throws -> Int {
        var config = ProxyConfig.testFixture()
        config.upstreams = []
        config.dnsEntries = entries
        config.dohProviders = ["http://127.0.0.1:\(dohPort)/dns-query"]
        config.localHost = "127.0.0.1"
        config.localPort = 9
        configure(&config)
        let frozen = config
        var tuning = DNSForwarderTuning()
        let network = Self.networkServer
        tuning.internalServerEndpoint = { server in ("127.0.0.1", server == network ? networkPort : internalPort) }
        tuning.internalAttemptTimeout = .milliseconds(200)
        tuning.internalDomainTimeout = .milliseconds(200)
        tuning.dohRequestTimeout = dohRequestTimeout
        tuning.networkResolverTimeout = networkResolverTimeout
        if let lookupWindow { tuning.lookupWindow = lookupWindow }
        let advance = clockAdvance
        tuning.now = { NIODeadline.now() + advance.withLockedValue { $0 } }
        let managed = managedDNSFirst
        let events = events
        let recoveries = recoveries
        let servers = networkServers
        let trusted = trustedMatch
        let fixedTable: (@Sendable () -> SplitDNSTable)? = splitDNS ?? table.map { fixed in { @Sendable in fixed } }
        let forwarder = LocalDNSForwarder(
            group: MultiThreadedEventLoopGroup.singleton,
            logger: RecordingLogSink(minLevel: .debug),
            configProvider: { frozen },
            splitDNSProvider: fixedTable,
            networkResolverProvider: {
                NetworkTrustState(
                    network: NetworkFingerprint(servers: servers.withLockedValue { $0 }, domains: ["corp.example"]),
                    match: trusted.withLockedValue { $0 },
                    managedDNSFirstAfterWake: managed.withLockedValue { $0 }
                )
            },
            trustSuggestion: trustSuggestion,
            proxyHostsProvider: proxyHosts,
            onResolutionRecovered: { recovery in recoveries.withLockedValue { $0.append(recovery) } },
            tuning: tuning,
            eventSink: { event in events.withLockedValue { $0.append(event) } }
        )
        self.forwarder = forwarder
        try await forwarder.start(host: "127.0.0.1", port: 0)
        return try XCTUnwrap(forwarder.listeningPort)
    }

    private func networkDNS(answering: Bool) async throws -> FakeSplitDNSServer {
        let server = try await FakeSplitDNSServer.start(domain: "", ip: Self.networkIP, matchingEverything: true)
        stops.append { await server.stop() }
        return server
    }

    private func silentServer() async throws -> SilentUDPServer {
        let server = try await SilentUDPServer.start()
        stops.append { await server.channel.closeForTest() }
        return server
    }

    private func dohProvider(silent: Bool) async throws -> AnsweringDoHProvider {
        let provider = try await AnsweringDoHProvider.start(group: MultiThreadedEventLoopGroup.singleton, ip: Self.publicIP, silent: silent)
        stops.append { await provider.channel.closeForTest() }
        return provider
    }

    private func events(named name: String) -> [RuntimeEvent] {
        events.withLockedValue { $0 }.filter { $0.event == name }
    }

    private func rawReply(_ name: String, port: Int, txID: UInt16 = 0x5D10) async throws -> [UInt8]? {
        let collector = UDPReplyCollector()
        let client = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(collector) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { client.close(promise: nil) }
        let query = DNSWireFormat.buildQuery(domain: name, txID: txID)
        var buffer = client.allocator.buffer(capacity: query.count)
        buffer.writeBytes(query)
        try await client.writeAndFlush(AddressedEnvelope(remoteAddress: try SocketAddress(ipAddress: "127.0.0.1", port: port), data: buffer)).get()
        for _ in 0..<1200 where collector.replies().isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        return collector.replies().first
    }
}

final class SilentUDPServer: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = AddressedEnvelope<ByteBuffer>

    private let count = NIOLockedValueBox(0)
    private(set) var channel: Channel!

    var port: Int { channel.localAddress?.port ?? 0 }
    var received: Int { count.withLockedValue { $0 } }

    static func start() async throws -> SilentUDPServer {
        let server = SilentUDPServer()
        server.channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(server) }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        count.withLockedValue { $0 += 1 }
    }
}
