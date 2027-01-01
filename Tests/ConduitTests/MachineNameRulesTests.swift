// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// The Mac's own name rules, read from a scratch hosts file and resolver directory and a scripted dynamic store (decision 0085).
final class MachineNameRulesTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private let store = NIOLockedValueBox<[String: [String: [String]]]?>([:])
    private let interfaces = NIOLockedValueBox<[String: String]>([:])

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("name-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("resolver"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testResolverFilesAreReadAsTheManualSaysAndInSearchOrder() throws {
        try write("resolver/corp.example", "# comment\nsearch_order 2\nnameserver 192.0.2.1\nnameserver 192.0.2.2.5353\nport 54\n")
        try write("resolver/second", "domain Corp.Example.\nsearch_order 1\nnameserver 2001:db8::1\n")
        try write("resolver/no-server", "port 53\n")
        try write("resolver/tunnel.example", "nameserver 127.0.0.1\nport \(TunnelResolverManager.resolverPort)\n")
        try write("resolver/.hidden", "nameserver 192.0.2.9\n")
        XCTAssertEqual(rules().read().rules, [
            SystemNameRule(domain: "corp.example", servers: [.init(address: "2001:db8::1")]),
            SystemNameRule(domain: "corp.example", servers: [
                .init(address: "192.0.2.1", port: 54), .init(address: "192.0.2.2", port: 5353),
            ]),
        ])
    }

    func testAChangedFileChangesTheReading() throws {
        let rules = rules()
        try write("resolver/corp.example", "nameserver 192.0.2.1\n")
        try write("hosts", "192.0.2.5 proxy.corp.example\n")
        let before = rules.read()
        XCTAssertEqual(rules.read(), before)
        try write("resolver/corp.example", "nameserver 192.0.2.200\n")
        XCTAssertEqual(rules.read().rules.first?.servers.first?.address, "192.0.2.200")
        try write("hosts", "192.0.2.50 proxy.corp.example\n")
        XCTAssertNotEqual(rules.read().hostsVersion, before.hostsVersion)
        XCTAssertEqual(rules.hostsAddresses(for: "proxy.corp.example"), ["192.0.2.50"])
    }

    func testAHostsFileListsEveryAddressOfANameAndNothingForAnother() throws {
        try write("hosts", "127.0.0.1 localhost\n192.0.2.5\tother Proxy.corp.example # proxy.comment\n2001:db8::5 proxy.corp.example\nnot-an-address proxy.corp.example\n")
        let rules = rules()
        XCTAssertEqual(rules.hostsAddresses(for: "proxy.corp.example"), ["192.0.2.5", "2001:db8::5"])
        XCTAssertNil(rules.hostsAddresses(for: "proxy.comment"))
        XCTAssertNil(rules.hostsAddresses(for: "proxy.corp.example.org"))
    }

    func testServicesThatClaimDomainsAreRulesAndConduitsOwnEntryIsNot() {
        store.withLockedValue { $0 = [
            "State:/Network/Service/vpn/DNS": ["SupplementalMatchDomains": ["Corp.Example", ""], "ServerAddresses": ["192.0.2.53", "nonsense"]],
            "State:/Network/Service/vpn/IPv4": ["InterfaceName": ["utun6"]],
            "State:/Network/Service/wifi/DNS": ["SearchDomains": ["home.example"], "ServerAddresses": ["192.0.2.1"]],
            PushedResolverReading.dnsEntryKey: ["SupplementalMatchDomains": ["corp.example"], "ServerAddresses": ["127.0.0.1"]],
        ] }
        XCTAssertEqual(rules().read().rules, [
            SystemNameRule(domain: "corp.example", servers: [.init(address: "192.0.2.53")], interface: "utun6"),
        ])
    }

    /// A full tunnel can name its domains without claiming them. Another service's search domains are no rule.
    func testAFullTunnelsOwnDomainsAreRulesToo() {
        func found(_ interface: String, overrides: Int, claims: [String] = []) -> [SystemNameRule] {
            MachineNameRules.serviceRules([
                "State:/Network/Service/vpn/DNS": [
                    "DomainName": "Corp.Example", "SearchDomains": ["de.corp.example"], "SupplementalMatchDomains": claims,
                    "ServerAddresses": ["192.0.2.53"],
                ] as [String: Any],
                "State:/Network/Service/vpn/IPv4": ["InterfaceName": interface, "OverridePrimary": overrides] as [String: Any],
            ]).map(\.rule)
        }
        XCTAssertEqual(found("utun6", overrides: 1), ["corp.example", "de.corp.example"].map {
            SystemNameRule(domain: $0, servers: [.init(address: "192.0.2.53")], interface: "utun6")
        })
        XCTAssertEqual(found("utun6", overrides: 1, claims: ["claimed.example"]).map(\.domain), ["claimed.example"])
        XCTAssertEqual(found("utun6", overrides: 0), [])
        XCTAssertEqual(found("en0", overrides: 1), [])
    }

    /// The order is the domain's own, by its place in the list, also past an entry that is no domain.
    func testAServicesOrderForADomainPutsItsRuleFirst() {
        func service(_ orders: [Int]?, _ server: String) -> [String: Any] {
            var dns: [String: Any] = ["SupplementalMatchDomains": ["", "corp.example"], "ServerAddresses": [server], "SearchOrder": 50]
            dns["SupplementalMatchOrders"] = orders
            return dns
        }
        let found = MachineNameRules.serviceRules([
            "State:/Network/Service/a/DNS": service([1, 200], "192.0.2.1"), "State:/Network/Service/b/DNS": service([300, 100], "192.0.2.2"),
            "State:/Network/Service/c/DNS": service(nil, "192.0.2.3"),
        ])
        XCTAssertEqual(found.map(\.order), [200, 100, 50])
    }

    /// macOS searches a tunnel's claimed domains too, after those it lists for that, unless it says not to.
    func testATunnelsClaimedDomainsAreSearchedUnlessItSaysNo() {
        func found(noSearch: Int) -> [String] {
            MachineNameRules(readStore: { _ in [
                "State:/Network/Service/vpn/DNS": [
                    "SupplementalMatchDomains": ["claimed.example", "listed.example"], "SearchDomains": ["listed.example"],
                    "SupplementalMatchDomainsNoSearch": noSearch, "ServerAddresses": ["192.0.2.53"], "InterfaceName": "utun6",
                ] as [String: Any],
            ] }).read().tunnelSearchDomains
        }
        XCTAssertEqual(found(noSearch: 0), ["listed.example", "claimed.example"])
        XCTAssertEqual(found(noSearch: 1), ["listed.example"])
    }

    /// Reading a pipe nobody writes to would hold every lookup.
    func testAPipeInTheResolverDirectoryIsPassedOver() throws {
        XCTAssertEqual(mkfifo(directory.appendingPathComponent("resolver/pipe.example").path, 0o644), 0)
        try write("resolver/corp.example", "nameserver 192.0.2.1\n")
        XCTAssertEqual(rules().read().rules.map(\.domain), ["corp.example"])
    }

    func testOnlyATunnelsSearchDomainsAreListed() {
        store.withLockedValue { $0 = [
            "State:/Network/Service/vpn/DNS": ["SearchDomains": ["de.corp.example", "corp.example"], "ServerAddresses": ["192.0.2.53"]],
            "State:/Network/Service/vpn/IPv4": ["InterfaceName": ["utun6"]],
            "State:/Network/Service/wifi/DNS": ["SearchDomains": ["home.example"], "ServerAddresses": ["192.0.2.1"]],
            "State:/Network/Service/wifi/IPv4": ["InterfaceName": ["en0"]],
        ] }
        XCTAssertEqual(rules().read().tunnelSearchDomains, ["de.corp.example", "corp.example"])
    }

    func testWhatCannotBeReadIsNamed() throws {
        store.withLockedValue { $0 = nil }
        try write("resolver/big", String(repeating: "#", count: 70_000))
        XCTAssertEqual(rules().read().unreadable, ["resolver_files", "network_services"])
    }

    func testAServersPathIsTheRulesOwnInterfaceElseTheRoute() {
        interfaces.withLockedValue { $0 = ["192.0.2.1": "en0", "192.0.2.2": "en7", "192.0.2.3": "utun4"] }
        store.withLockedValue { $0 = [PushedResolverReading.globalIPv4Key: ["PrimaryInterface": ["en0"]]] }
        let rules = rules()
        XCTAssertEqual(rules.path(to: "127.0.0.1", interface: nil), .thisMac)
        XCTAssertEqual(rules.path(to: "192.0.2.1", interface: nil), .network(interface: "en0", isPrimary: true))
        XCTAssertEqual(rules.path(to: "192.0.2.2", interface: nil), .network(interface: "en7", isPrimary: false))
        XCTAssertEqual(rules.path(to: "192.0.2.3", interface: nil), .tunnel(interface: "utun4"))
        XCTAssertEqual(rules.path(to: "192.0.2.1", interface: "utun6"), .tunnel(interface: "utun6"))
        XCTAssertEqual(rules.path(to: "192.0.2.4", interface: nil), .unreachable)
    }

    /// The real adapters answer on this Mac: a cheap check that the store and the route lookup work at all.
    func testTheRealStoreAndRoutesAnswer() {
        let real = MachineNameRules()
        XCTAssertFalse(real.read().unreadable.contains("network_services"))
        XCTAssertEqual(real.hostsAddresses(for: "broadcasthost"), ["255.255.255.255"])
        XCTAssertEqual(SystemSocketPaths.interface(toward: "127.0.0.1"), "lo0")
    }

    private func write(_ path: String, _ text: String) throws {
        try text.write(to: directory.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    private func rules() -> MachineNameRules {
        let store = store, interfaces = interfaces
        return MachineNameRules(
            hostsFile: directory.appendingPathComponent("hosts").path,
            resolverDirectory: directory.appendingPathComponent("resolver").path,
            // Interface names are single strings in the store; the script holds each as a list of one.
            readStore: { _ in
                store.withLockedValue { $0 }?.mapValues { keys in
                    keys.reduce(into: [String: Any]()) { values, key in
                        let isOne = ["InterfaceName", "PrimaryInterface"].contains(key.key)
                        values[key.key] = isOne ? key.value[0] as Any : key.value as Any
                    }
                }
            },
            routeInterface: { server in interfaces.withLockedValue { $0[server] } }
        )
    }
}
