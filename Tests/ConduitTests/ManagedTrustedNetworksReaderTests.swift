// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// A configuration profile's trusted networks (decision 0058): the same rules and bounds as a user's entry, with a bad
/// entry dropped and counted rather than fatal.
final class ManagedTrustedNetworksReaderTests: XCTestCase {
    private func read(_ values: [String: Any]) -> ManagedTrustedNetworks {
        ManagedTrustedNetworksReader.read(FakeManagedPreferences(values))
    }

    func testNoProfileMeansNoEntriesAndUserEntriesAllowed() {
        XCTAssertEqual(read([:]), .none)
    }

    func testAGoodEntryIsReadWithItsDefaultsAndNormalizedDomains() {
        let managed = read(["TrustedNetworks": [
            ["Name": "Corp", "DNSServers": ["10.0.0.53", " 10.0.1.53"], "Domains": ["Corp.Example."]],
            ["Name": "Lab", "DNSServers": "192.0.2.53", "Enabled": false],
        ]])
        XCTAssertEqual(managed.dropped, 0)
        XCTAssertEqual(managed.entries.map(\.name), ["Corp", "Lab"])
        XCTAssertEqual(managed.entries[0].dnsServers, ["10.0.0.53", "10.0.1.53"])
        XCTAssertEqual(managed.entries[0].domains, ["corp.example"])
        XCTAssertTrue(managed.entries[0].enabled, "Enabled defaults to true")
        XCTAssertFalse(managed.entries[1].enabled)
        XCTAssertEqual(managed.entries[1].domains, [])
        XCTAssertEqual(read(["TrustedNetworks": [["Name": "Corp", "DNSServers": ["10.0.0.53"]]]]).entries[0].id,
                       managed.entries[0].id, "the same position keeps its identity")
    }

    func testInvalidEntriesAreDroppedAndTheRestKept() {
        let managed = read(["TrustedNetworks": [
            ["Name": "", "DNSServers": ["10.0.0.53"]],
            ["Name": "Loopback", "DNSServers": ["127.0.0.1"]],
            ["Name": "No servers"],
            ["Name": "Bad domain", "DNSServers": ["10.0.0.53"], "Domains": ["corp..example"]],
            ["Name": "Enabled not a Bool", "DNSServers": ["10.0.0.53"], "Enabled": "yes"],
            ["Name": "Mixed list", "DNSServers": ["10.0.0.53", 7]],
            "not a dictionary",
            ["Name": "Good", "DNSServers": ["10.0.0.53"]],
        ]])
        XCTAssertEqual(managed.entries.map(\.name), ["Good"])
        XCTAssertEqual(managed.dropped, 7)
        XCTAssertEqual(read(["TrustedNetworks": "not a list"]).dropped, 1)
    }

    func testTheListIsCappedAtSixteen() {
        let list = (0..<20).map { ["Name": "N\($0)", "DNSServers": ["10.0.0.\($0 + 1)"]] as [String: Any] }
        let managed = read(["TrustedNetworks": list])
        XCTAssertEqual(managed.entries.count, 16)
        XCTAssertEqual(managed.dropped, 4)
    }

    func testAllowUserTrustedNetworksFalseIgnoresTheUsersEntries() {
        let managed = read(["AllowUserTrustedNetworks": false])
        XCTAssertFalse(managed.allowsUserEntries)
        let user = TrustedNetwork(name: "Mine", dnsServers: ["10.0.0.53"])
        XCTAssertTrue(TrustedNetworks.effective(managed: managed, user: [user]).isEmpty)
    }
}
