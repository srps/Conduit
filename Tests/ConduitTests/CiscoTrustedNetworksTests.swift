// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// Cisco Secure Client's trusted network detection, imported as read-only entries (decision 0058 item 10). Every
/// profile here is a placeholder built in the test; the real `/opt/cisco` is never read.
final class CiscoTrustedNetworksTests: XCTestCase {
    private static let hash = String(repeating: "9F", count: 32)

    /// The shape a Cisco Secure Client VPN profile has: a namespace, mixed content in `AutomaticVPNPolicy` and settings
    /// Conduit does not read around the ones it does.
    static func profile(
        domains: String? = "*.corp.example, vpn-lab.corp.example",
        servers: String? = "192.0.2.53,192.0.2.54",
        https: String? = nil
    ) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <AnyConnectProfile xmlns="http://schemas.xmlsoap.org/encoding/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
          <ClientInitialization>
            <UseStartBeforeLogon UserControllable="true">false</UseStartBeforeLogon>
            <AutomaticVPNPolicy>true
              \(domains.map { "<TrustedDNSDomains>\($0)</TrustedDNSDomains>" } ?? "")
              \(servers.map { "<TrustedDNSServers>\($0)</TrustedDNSServers>" } ?? "")
              \(https ?? "")
              <TrustedNetworkPolicy>Disconnect</TrustedNetworkPolicy>
              <UntrustedNetworkPolicy>Connect</UntrustedNetworkPolicy>
              <AlwaysOn>false</AlwaysOn>
            </AutomaticVPNPolicy>
          </ClientInitialization>
          <ServerList>
            <HostEntry>
              <HostName>Corp VPN</HostName>
              <HostAddress>vpn.corp.example</HostAddress>
            </HostEntry>
          </ServerList>
        </AnyConnectProfile>
        """
    }

    static func httpsServer(_ address: String = "tnd.corp.example", port: String? = "443", hash: String = hash) -> String {
        """
        <TrustedHttpsServerList>
          <TrustedHttpsServer>
            <Address>\(address)</Address>
            \(port.map { "<Port>\($0)</Port>" } ?? "")
            <CertificateHash>\(hash)</CertificateHash>
          </TrustedHttpsServer>
        </TrustedHttpsServerList>
        """
    }

    func testTheParserReadsTheTrustedNetworkSettingsOfARealisticProfile() throws {
        let settings = try XCTUnwrap(CiscoProfileParser.parse(Data(Self.profile(https: Self.httpsServer()).utf8)))
        XCTAssertEqual(settings.domains, ["*.corp.example", "vpn-lab.corp.example"])
        XCTAssertEqual(settings.servers, ["192.0.2.53", "192.0.2.54"])
        XCTAssertEqual(settings.httpsServers, [.init(address: "tnd.corp.example", port: 443, certificateHash: Self.hash)])
    }

    func testSettingsOutsideTheAutomaticVPNPolicyAreIgnoredAndMalformedXMLIsRefused() throws {
        let outside = """
        <AnyConnectProfile><TrustedDNSDomains>corp.example</TrustedDNSDomains><AutomaticVPNPolicy>false</AutomaticVPNPolicy></AnyConnectProfile>
        """
        XCTAssertEqual(CiscoProfileParser.parse(Data(outside.utf8))?.isEmpty, true)
        XCTAssertNil(CiscoProfileParser.parse(Data("<AnyConnectProfile><AutomaticVPNPolicy>".utf8)))
    }

    func testEachProfileBecomesOneReadOnlyEntry() throws {
        let directory = FakeCiscoProfileDirectory()
        directory.set("corp-vpn.xml", contents: Self.profile(https: Self.httpsServer()))
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.profiles, 1)
        XCTAssertEqual(imported.dropped, 0)
        let entry = try XCTUnwrap(imported.entries.first)
        XCTAssertEqual(entry.name, "corp-vpn.xml")
        XCTAssertEqual(entry.domains, ["*.corp.example", "vpn-lab.corp.example"])
        XCTAssertEqual(entry.dnsServers, ["192.0.2.53", "192.0.2.54"])
        XCTAssertEqual(entry.httpsProbe, TrustedNetworkProbe(host: "tnd.corp.example", port: 443, certificateSHA256: [Self.hash.lowercased()]))
        XCTAssertNil(entry.problem(as: .cisco))
    }

    func testSameFilenameInBothDirectoriesKeepsDistinctStableRowsAndProbes() throws {
        let directory = FakeCiscoProfileDirectory()
        let paths = SystemCiscoProfileDirectory.directories.map { $0 + "/office.xml" }
        let profile = Self.profile(https: Self.httpsServer())
        for path in paths { directory.set(path, contents: profile) }
        let files = directory.profileFiles()
        let imported = CiscoTrustedNetworksImport.read(files, from: directory)
        XCTAssertEqual(imported.entries.map(\.name), ["office.xml", "office.xml"], "Display the short filename in both rows (#474)")
        let ids = imported.entries.map(\.id)
        XCTAssertEqual(Set(ids).count, 2, "Include the profile directory in the identity of same-named Cisco rows (#474, decision 0058)")
        let effective = TrustedNetworks.effective(managed: .none, imported: imported, user: [])
        XCTAssertEqual(Set(effective.compactMap(\.probeKey)).count, 2, "Even identical probe settings belong to separate Cisco files (#474)")

        let reversed = CiscoTrustedNetworksImport.read(files.reversed(), from: directory)
        XCTAssertEqual(reversed.entries.map(\.id), Array(ids.reversed()), "Row identity must follow the file, independent of listing order (#474)")
        let removed = try XCTUnwrap(files.first)
        directory.remove(removed.path)
        let remaining = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(remaining.entries.map(\.id), Array(ids.dropFirst()), "Removing the other profile must not re-key its namesake (#474)")
        directory.set(removed.path, contents: Self.profile(servers: "192.0.2.14"))
        let reread = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(reread.entries.map(\.id), ids, "A new timestamp and edited settings keep the same path's identity (#474)")
    }

    func testMissingFieldsAreToleratedWhereCiscoToleratesThem() throws {
        let directory = FakeCiscoProfileDirectory()
        directory.set("a-domains-only.xml", contents: Self.profile(servers: nil))
        directory.set("b-servers-only.xml", contents: Self.profile(domains: nil))
        directory.set("c-no-port.xml", contents: Self.profile(https: Self.httpsServer(port: nil)))
        directory.set("d-no-hash.xml", contents: Self.profile(https: """
            <TrustedHttpsServerList><TrustedHttpsServer><Address>tnd.corp.example</Address></TrustedHttpsServer></TrustedHttpsServerList>
            """))
        directory.set("e-nothing.xml", contents: Self.profile(domains: nil, servers: nil))
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.entries.map(\.name), ["a-domains-only.xml", "b-servers-only.xml", "c-no-port.xml", "d-no-hash.xml"])
        XCTAssertEqual(imported.entries[0].dnsServers, [])
        XCTAssertEqual(imported.entries[1].domains, [])
        XCTAssertEqual(imported.entries[2].httpsProbe?.port, 443, "the port defaults to 443")
        XCTAssertNil(imported.entries[3].httpsProbe, "a server with no hash cannot be pinned")
        XCTAssertEqual(imported.profiles, 5)
        XCTAssertEqual(imported.dropped, 0, "a profile with no trusted-network setting is not an entry, and not a fault")
    }

    func testAnOversizeAnUnreadableOrAnInvalidProfileIsDroppedAndCounted() {
        let directory = FakeCiscoProfileDirectory()
        directory.set("big.xml", contents: Self.profile() + String(repeating: " ", count: CiscoTrustedNetworksImport.maximumProfileBytes))
        directory.set("broken.xml", contents: "<AnyConnectProfile>")
        directory.set("loopback.xml", contents: Self.profile(servers: "127.0.0.1"))
        directory.set("wildcard-server.xml", contents: Self.profile(servers: "192.0.2.*"))
        directory.set("good.xml", contents: Self.profile())
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.entries.map(\.name), ["good.xml"])
        XCTAssertEqual(imported.dropped, 4)
    }

    func testCiscosGlobDomainIsImportedAndMatchesLikeCisco() throws {
        let directory = FakeCiscoProfileDirectory()
        directory.set("corp-vpn.xml", contents: Self.profile(domains: "*.corp.example,*corp-lab.example", servers: nil))
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.dropped, 0)
        XCTAssertEqual(imported.droppedValues, 0)
        let entry = try XCTUnwrap(imported.entries.first)
        XCTAssertEqual(entry.domains, ["*.corp.example", "*corp-lab.example"])
        XCTAssertNil(entry.problem(as: .cisco))
        XCTAssertTrue(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["eu.corp-lab.example"])))
        XCTAssertTrue(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["mycorp-lab.example"])),
                      "*text matches any name ending in the text, as Cisco matches")
        XCTAssertTrue(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp-lab.example"])))
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp.example"])),
                       "*.suffix never matches the suffix itself")
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp-lab.example.net"])))
    }

    func testOneInvalidValueIsLeftOutAndTheProfileKept() throws {
        let directory = FakeCiscoProfileDirectory()
        directory.set("corp-vpn.xml", contents: Self.profile(domains: "*.corp.example,not a domain", servers: "192.0.2.53,192.0.2.*"))
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.dropped, 0)
        XCTAssertEqual(imported.droppedValues, 2)
        XCTAssertEqual(imported.firstProblem, "domain 2 is not a domain name, or * and one")
        let entry = try XCTUnwrap(imported.entries.first)
        XCTAssertEqual(entry.domains, ["*.corp.example"])
        XCTAssertEqual(entry.dnsServers, ["192.0.2.53"])
    }

    func testAProfileLeftWithNoneOfAKindIsDroppedRatherThanWidened() {
        // Dropping the only server would leave a domain-only entry that matches any servers: wider than the profile.
        let directory = FakeCiscoProfileDirectory()
        directory.set("servers.xml", contents: Self.profile(domains: "*.corp.example", servers: "192.0.2.*"))
        directory.set("domains.xml", contents: Self.profile(domains: "not a domain", servers: "192.0.2.53"))
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.entries, [])
        XCTAssertEqual(imported.dropped, 2)
        XCTAssertNotNil(imported.firstProblem)
    }

    func testAtMostEightProfilesAreRead() {
        let directory = FakeCiscoProfileDirectory()
        for index in 0..<10 {
            directory.set("p\(index).xml", contents: Self.profile())
        }
        let imported = CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory)
        XCTAssertEqual(imported.profiles, 8)
        XCTAssertEqual(imported.entries.count, 8)
        XCTAssertEqual(imported.dropped, 2)
        XCTAssertEqual(directory.contentReads, 8, "the rest are never opened")
    }

    func testTheFilesAreReadAgainOnlyWhenTheirModificationTimesChange() {
        let directory = FakeCiscoProfileDirectory()
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        directory.set("corp-vpn.xml", contents: Self.profile(), modified: stamp)
        var importer = CiscoTrustedNetworksImport()
        XCTAssertEqual(importer.refresh(from: directory).entries.count, 1)
        XCTAssertEqual(importer.refresh(from: directory).entries.count, 1)
        XCTAssertEqual(directory.contentReads, 1, "an unchanged listing is not read again")
        directory.set("corp-vpn.xml", contents: Self.profile(servers: nil), modified: stamp.addingTimeInterval(60))
        XCTAssertEqual(importer.refresh(from: directory).entries.first?.dnsServers, [])
        XCTAssertEqual(directory.contentReads, 2)
    }

    func testAnImportedEntryFollowsCiscosRuleThatDomainsAndServersMustBothMatch() throws {
        let directory = FakeCiscoProfileDirectory()
        directory.set("corp-vpn.xml", contents: Self.profile(domains: "*.corp.example", servers: "192.0.2.53"))
        let entry = try XCTUnwrap(CiscoTrustedNetworksImport.read(directory.profileFiles(), from: directory).entries.first)
        XCTAssertTrue(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["eu.corp.example"])))
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["198.51.100.1"], domains: ["eu.corp.example"])))
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["home.example"])))
    }

    func testTheProfileSwitchOverridesTheSettingAndReadsTheProbe() throws {
        let preferences = FakeManagedPreferences([
            ManagedTrustedNetworksReader.importCiscoTrustedNetworksKey: false,
            ManagedTrustedNetworksReader.trustedNetworksKey: [[
                "Name": "Office", "DNSServers": ["192.0.2.53"],
                "HTTPSProbe": ["Host": "TND.corp.example", "CertificateSHA256": Self.hash],
            ]],
        ])
        let managed = ManagedTrustedNetworksReader.read(preferences)
        XCTAssertEqual(managed.importsCisco, false)
        XCTAssertEqual(managed.entries.first?.httpsProbe, TrustedNetworkProbe(
            host: "tnd.corp.example", port: 443, certificateSHA256: [Self.hash.lowercased()]
        ))
        XCTAssertNil(ManagedTrustedNetworksReader.read(FakeManagedPreferences()).importsCisco, "unset, the setting decides")

        let badProbe = ManagedTrustedNetworksReader.read(FakeManagedPreferences([
            ManagedTrustedNetworksReader.trustedNetworksKey: [
                ["Name": "Office", "DNSServers": ["192.0.2.53"], "HTTPSProbe": ["Host": "tnd.corp.example"]],
                ["Name": "Lab", "DNSServers": ["192.0.2.54"], "HTTPSProbe": "tnd.corp.example"],
            ],
        ]))
        XCTAssertEqual(badProbe.entries.count, 0)
        XCTAssertEqual(badProbe.dropped, 2, "a probe without pins, or not a dictionary, drops its entry")
    }
}
