// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

final class DNSConfigDefaultsTests: XCTestCase {
    func testManageSystemDNSDefaultsFalse() {
        let platform = PlatformIntegrationConfig()
        XCTAssertFalse(platform.manageSystemDNS)
    }

    func testManageSystemDNSRoundTrips() throws {
        var platform = PlatformIntegrationConfig()
        platform.manageSystemDNS = true

        let data = try JSONEncoder().encode(platform)
        let decoded = try JSONDecoder().decode(PlatformIntegrationConfig.self, from: data)
        XCTAssertTrue(decoded.manageSystemDNS)
    }

    func testManageSystemDNSDecodesWithMissingField() throws {
        let json = "{}".data(using: .utf8)!
        let platform = try JSONDecoder().decode(PlatformIntegrationConfig.self, from: json)
        XCTAssertFalse(platform.manageSystemDNS, "Missing field should default to false")
    }

    func testDohProvidersDefaultHasThreeEntries() {
        let config = ProxyConfig.testFixture()
        XCTAssertEqual(config.dohProviders.count, 3)
    }

    /// The default providers must be addressable without DNS.
    ///
    /// This is the invariant, not which vendors are listed: the DoH path exists
    /// for networks whose nameservers cannot resolve public names, and on such a
    /// network a provider named by hostname cannot be reached at all. Asserting
    /// on the host being an IP literal keeps a future edit from quietly
    /// reintroducing the bootstrap dependency.
    func testDohProviderDefaultsAreAddressableWithoutDNS() throws {
        for provider in DNSSection.defaultDoHProviders {
            let host = try XCTUnwrap(URL(string: provider)?.host, "\(provider) has no host")
            var parsed = in_addr()
            XCTAssertEqual(
                host.withCString { inet_pton(AF_INET, $0, &parsed) }, 1,
                "\(provider) is addressed by hostname; DoH must not need DNS to bootstrap DNS"
            )
        }
    }

    /// Guards the migration's recognition test in `ProxyConfigPersistence`:
    /// if these two lists ever overlap, a migrated config would be rewritten
    /// back to a blocked default.
    func testLegacyAndCurrentDoHDefaultsAreDisjoint() {
        let legacy = Set(DNSSection.legacyHostnameDoHProviders)
        let current = Set(DNSSection.defaultDoHProviders)
        XCTAssertTrue(legacy.isDisjoint(with: current))
    }

    func testDohProvidersRoundTrip() throws {
        var config = ProxyConfig.testFixture()
        config.dohProviders = ["https://custom.doh.example/dns-query"]

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(ProxyConfig.self, from: data)
        XCTAssertEqual(decoded.dohProviders, ["https://custom.doh.example/dns-query"])
    }

    func testDohProvidersDecodesWithMissingField() throws {
        let json = "{}".data(using: .utf8)!
        let config = try JSONDecoder().decode(ProxyConfig.self, from: json)
        XCTAssertEqual(config.dohProviders.count, 3, "Missing field should get defaults")
    }
}
