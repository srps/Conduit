// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ConduitShared
@testable import ProxyKernel

/// Trusted networks (decision 0058): the shared validator, the match rule and the configuration file round trip.
final class TrustedNetworkTests: XCTestCase {
    private let office = TrustedNetwork(name: "Office", dnsServers: ["10.0.0.53", "10.0.1.53"], domains: ["corp.example"])

    // MARK: - Validation

    func testAUsableEntryHasNoProblem() {
        XCTAssertNil(office.problem)
        XCTAssertNil(TrustedNetwork(name: "Lab", dnsServers: ["fd00::53"]).problem, "domains are optional")
    }

    func testEachRuleOfTheValidatorRefusesItsEntry() {
        let cases: [(String, TrustedNetwork)] = [
            ("blank name", TrustedNetwork(name: "  ", dnsServers: ["10.0.0.53"])),
            ("long name", TrustedNetwork(name: String(repeating: "n", count: 1_025), dnsServers: ["10.0.0.53"])),
            ("no server", TrustedNetwork(name: "A", dnsServers: [])),
            ("five servers", TrustedNetwork(name: "A", dnsServers: (1...5).map { "10.0.0.\($0)" })),
            ("host name server", TrustedNetwork(name: "A", dnsServers: ["dns.corp.example"])),
            ("loopback v4", TrustedNetwork(name: "A", dnsServers: ["127.0.0.1"])),
            ("loopback v6", TrustedNetwork(name: "A", dnsServers: ["::1"])),
            ("mapped loopback", TrustedNetwork(name: "A", dnsServers: ["::ffff:127.0.0.1"])),
            ("duplicate server", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53", "10.0.0.53"])),
            ("nine domains", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53"], domains: (1...9).map { "d\($0).example" })),
            ("upper-case domain", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53"], domains: ["Corp.example"])),
            ("trailing dot", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53"], domains: ["corp.example."])),
            ("invalid domain", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53"], domains: ["corp..example"])),
            ("duplicate domain", TrustedNetwork(name: "A", dnsServers: ["10.0.0.53"], domains: ["corp.example", "corp.example"])),
        ]
        for (label, network) in cases {
            XCTAssertNotNil(network.problem, label)
        }
    }

    func testValidationReportsAnUnusableEntryByIndexWithoutBlockingTheProxy() throws {
        var config = ProxyConfig()
        config.dns.trustedNetworks = [office, TrustedNetwork(name: "Bad", dnsServers: ["127.0.0.1"])]
        let errors = config.validate().filter { if case .invalidTrustedNetwork = $0 { true } else { false } }
        XCTAssertEqual(errors.count, 1)
        let error = try XCTUnwrap(errors.first)
        XCTAssertEqual(error.check, "invalid_trusted_network field=dns.trustedNetworks[1]")
        XCTAssertFalse(error.blocksProxyStart, "an unusable entry only leaves the network untrusted")
    }

    // MARK: - Match

    func testTheMatchTable() {
        let rows: [(String, TrustedNetwork, NetworkFingerprint, Bool)] = [
            ("servers and domain", office, .init(servers: ["10.0.0.53"], domains: ["corp.example"]), true),
            ("all servers among the entry's", office, .init(servers: ["10.0.1.53", "10.0.0.53"], domains: ["corp.example"]), true),
            ("one server outside", office, .init(servers: ["10.0.0.53", "10.9.9.9"], domains: ["corp.example"]), false),
            ("no servers reported", office, .init(servers: [], domains: ["corp.example"]), false),
            ("domain missing", office, .init(servers: ["10.0.0.53"], domains: []), false),
            ("another domain", office, .init(servers: ["10.0.0.53"], domains: ["other.example"]), false),
            ("one of several domains", office, .init(servers: ["10.0.0.53"], domains: ["lan", "corp.example"]), true),
            ("disabled", TrustedNetwork(name: "Off", enabled: false, dnsServers: ["10.0.0.53"]), .init(servers: ["10.0.0.53"], domains: []), false),
            ("servers only entry", TrustedNetwork(name: "Lab", dnsServers: ["10.0.0.53"]), .init(servers: ["10.0.0.53"], domains: ["any.example"]), true),
            ("a parent domain is not the domain", office, .init(servers: ["10.0.0.53"], domains: ["example"]), false),
        ]
        for (label, entry, network, expected) in rows {
            XCTAssertEqual(entry.matches(network), expected, label)
        }
    }

    func testTheFirstMatchingEntryInListOrderWinsAndManagedEntriesComeFirst() {
        let user = TrustedNetwork(name: "Mine", dnsServers: ["10.0.0.53"])
        let managed = TrustedNetwork(name: "Corp", dnsServers: ["10.0.0.53", "10.0.1.53"])
        let profile = ManagedTrustedNetworks(entries: [managed], dropped: 0, allowsUserEntries: true)
        let effective = TrustedNetworks.effective(managed: profile, user: [user])
        XCTAssertEqual(effective.map(\.source), [.managed, .user])
        let match = TrustedNetworks.evaluate(effective, network: .init(servers: ["10.0.0.53"], domains: []), probes: [:]).match
        XCTAssertEqual(match?.network.name, "Corp")
        XCTAssertEqual(match?.source, .managed)
    }

    func testAProfileThatForbidsUserEntriesLeavesOnlyItsOwn() {
        let user = TrustedNetwork(name: "Mine", dnsServers: ["10.0.0.53"])
        let profile = ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: false)
        XCTAssertTrue(TrustedNetworks.effective(managed: profile, user: [user]).isEmpty)
        XCTAssertNil(TrustedNetworks.evaluate(
            TrustedNetworks.effective(managed: profile, user: [user]), network: .init(servers: ["10.0.0.53"], domains: []), probes: [:]
        ).match)
    }

    func testAnUnusableEntryNeverMatches() {
        let bad = TrustedNetwork(name: "", dnsServers: ["10.0.0.53"])
        XCTAssertTrue(TrustedNetworks.effective(managed: .none, user: [bad]).isEmpty)
    }

    // MARK: - Configuration file

    func testTrustedNetworksRoundTripThroughTheFileAndAMissingKeyIsEmpty() throws {
        var config = ProxyConfig()
        config.dns.trustedNetworks = [office, TrustedNetwork(name: "Lab", enabled: false, dnsServers: ["fd00::53"])]
        XCTAssertNil(config.resourceViolation())
        let encoded = try CanonicalJSON.encoder().encode(config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("conduit-trusted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try encoded.write(to: url)
        let loaded = try ProxyConfigPersistence.loadMigrating(from: url, saveMigrated: false).config
        XCTAssertEqual(loaded.dns.trustedNetworks, config.dns.trustedNetworks)
        XCTAssertEqual(loaded.dnsTrustedNetworks, config.dns.trustedNetworks, "the flat alias reads the section")

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(object["dnsTrustedNetworks"], "the file key is dnsTrustedNetworks")
        object.removeValue(forKey: "dnsTrustedNetworks")
        let older = try JSONSerialization.data(withJSONObject: object)
        try older.write(to: url)
        XCTAssertEqual(try ProxyConfigPersistence.loadMigrating(from: url, saveMigrated: false).config.dns.trustedNetworks, [])
    }

    func testTheCountCeilingIsSixteen() {
        var config = ProxyConfig()
        config.dns.trustedNetworks = Array(repeating: office, count: 16)
        XCTAssertNil(config.resourceViolation())
        config.dns.trustedNetworks.append(office)
        XCTAssertEqual(config.resourceViolation(), DomainResourceViolation(.trustedNetworks, 16))
    }
}

/// The orchestrator's trust evaluation: the effective list against the network, swapped into the forwarder's box, with
/// one `dns.trusted_network_changed` per change of the matched entry.
final class ProxyOrchestratorNetworkTrustTests: XCTestCase {
    private let office = NetworkFingerprint(servers: ["10.0.0.53"], domains: ["corp.example"])

    @RuntimeActor private func changes(_ orchestrator: ProxyOrchestrator) -> [String] {
        orchestrator.eventLog.events.filter { $0.event == "dns.trusted_network_changed" }.map { $0.detail ?? "" }
    }

    @RuntimeActor func testTheMatchFollowsTheNetworkTheConfigAndTheProfile() async {
        var config = ProxyConfig.testFixture()
        config.dns.trustedNetworks = [TrustedNetwork(name: "Office LAN", dnsServers: ["10.0.0.53"], domains: ["corp.example"])]
        let orchestrator = ProxyOrchestrator(config: config)

        XCTAssertTrue(orchestrator.applyNetworkFingerprint(office))
        XCTAssertFalse(orchestrator.applyNetworkFingerprint(office), "the same reading changes nothing")
        XCTAssertEqual(orchestrator.networkTrust.match?.network.name, "Office LAN")
        XCTAssertEqual(orchestrator.snapshot.networkTrust, NetworkTrustDisplay(
            network: office, matchedID: orchestrator.config.dns.trustedNetworks[0].id, matchedSource: .user
        ))

        orchestrator.applyManagedTrustedNetworks(ManagedTrustedNetworks(
            entries: [TrustedNetwork(name: "Corp", dnsServers: ["10.0.0.53"])], dropped: 1, allowsUserEntries: true
        ))
        XCTAssertEqual(orchestrator.networkTrust.match?.source, .managed, "a profile's entry comes first")

        orchestrator.applyManagedTrustedNetworks(ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: false))
        XCTAssertNil(orchestrator.networkTrust.match, "a profile that forbids user entries leaves none")

        orchestrator.applyManagedTrustedNetworks(.none)
        orchestrator.applyNetworkFingerprint(NetworkFingerprint(servers: ["192.0.2.1"], domains: []))
        XCTAssertNil(orchestrator.networkTrust.match, "a café is not the office")
        XCTAssertEqual(orchestrator.networkResolverServers, ["192.0.2.1"])

        orchestrator.applyNetworkFingerprint(office)
        var edited = orchestrator.config
        edited.dns.trustedNetworks[0].enabled = false
        orchestrator.config = edited
        XCTAssertNil(orchestrator.networkTrust.match, "a disabled entry matches nothing")

        XCTAssertEqual(changes(orchestrator), [
            "network=Office_LAN source=user servers=1 domains=1",
            "network=Corp source=managed servers=1 domains=1",
            "network=none source=none servers=1 domains=1",
            "network=Office_LAN source=user servers=1 domains=1",
            "network=none source=none servers=1 domains=0",
            "network=Office_LAN source=user servers=1 domains=1",
            "network=none source=none servers=1 domains=1",
        ], "one event per change of the match, counts and the entry's name only")
    }
}
