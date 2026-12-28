// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOPosix
import XCTest
@testable import ConduitShared
@testable import PlatformMac
@testable import ProxyKernel

/// Trusted network detection (decision 0058 items 9 to 11): the probe and Cisco rules of the shared validator, the
/// evaluation with probe outcomes, and the merge order.
final class TrustedNetworkDetectionModelTests: XCTestCase {
    private static let pin = String(repeating: "ab", count: 32)
    private let probe = TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: [pin])
    private let office = NetworkFingerprint(servers: ["192.0.2.53"], domains: ["eu.corp.example"])

    func testAProbeIsValidatedWithItsEntry() {
        XCTAssertNil(probe.problem)
        XCTAssertEqual(probe.port, 443, "the port defaults to 443")
        XCTAssertNil(TrustedNetworkProbe(host: "192.0.2.10", port: 8443, certificateSHA256: [Self.pin]).problem, "an IP literal host")
        let cases: [(String, TrustedNetworkProbe)] = [
            ("no pin", TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: [])),
            ("five pins", TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: (0..<5).map { String(repeating: "\($0)", count: 64) })),
            ("short pin", TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: ["abcd"])),
            ("upper-case pin", TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: [Self.pin.uppercased()])),
            ("duplicate pin", TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: [Self.pin, Self.pin])),
            ("bad host", TrustedNetworkProbe(host: "tnd..corp.example", certificateSHA256: [Self.pin])),
            ("port zero", TrustedNetworkProbe(host: "tnd.corp.example", port: 0, certificateSHA256: [Self.pin])),
        ]
        for (label, bad) in cases {
            XCTAssertNotNil(bad.problem, label)
            let entry = TrustedNetwork(name: "Office", dnsServers: ["192.0.2.53"], httpsProbe: bad)
            XCTAssertEqual(entry.problem?.hasPrefix("its HTTPS probe"), true, "the entry reports its probe's problem: \(label)")
        }
        XCTAssertEqual(TrustedNetworkProbe.normalizedPin("AB:CD ef"), "abcdef", "a viewer's colons and spaces are removed")
    }

    func testOnlyAnImportedEntryMayNameNoServerAndItNeedsADomainOrAServer() {
        let domainsOnly = TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["*.corp.example"])
        XCTAssertNil(domainsOnly.problem(as: .cisco))
        XCTAssertNotNil(domainsOnly.problem(as: .user))
        XCTAssertNotNil(domainsOnly.problem(as: .managed))
        XCTAssertNotNil(TrustedNetwork(name: "vpn.xml", dnsServers: []).problem(as: .cisco), "neither a domain nor a server")
    }

    func testAStarDomainMatchesTheNamesUnderItButNotItself() {
        let entry = TrustedNetwork(name: "Office", dnsServers: ["192.0.2.53"], domains: ["*.corp.example"])
        XCTAssertNil(entry.problem)
        XCTAssertTrue(entry.matches(office))
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp.example"])))
        XCTAssertFalse(entry.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["evilcorp.example"])))
        XCTAssertNotNil(TrustedNetwork(name: "A", dnsServers: ["192.0.2.53"], domains: ["*.*.corp.example"]).problem)
        // `*text` is Cisco Secure Client's own wildcard and matches any name ending in the text, so it is as broad as
        // whoever wrote it chose: `*corp.example` matches `evilcorp.example`, where `*.corp.example` does not.
        let glob = TrustedNetwork(name: "A", dnsServers: ["192.0.2.53"], domains: ["*corp.example"])
        XCTAssertNil(glob.problem)
        XCTAssertTrue(glob.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["evilcorp.example"])))
        XCTAssertNotNil(TrustedNetwork(name: "A", dnsServers: ["192.0.2.53"], domains: ["*"]).problem)
        XCTAssertNotNil(TrustedNetwork(name: "A", dnsServers: ["192.0.2.53"], domains: ["**corp.example"]).problem)
    }

    func testANetworkNamesTheOrganizationOnlyThroughADomainInTheProxiesDomain() {
        XCTAssertTrue(office.namesTheOrganization(of: "proxy.corp.example"), "eu.corp.example and corp.example")
        XCTAssertTrue(office.namesTheOrganization(of: "PAC.Corp.Example."))
        XCTAssertFalse(NetworkFingerprint(servers: ["192.0.2.53"], domains: []).namesTheOrganization(of: "proxy.corp.example"),
                       "a home router that names no domain")
        XCTAssertFalse(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["home.arpa"]).namesTheOrganization(of: "proxy.corp.example"))
        XCTAssertFalse(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["home"]).namesTheOrganization(of: "home"))
        XCTAssertEqual(NetworkFingerprint.organizationDomain(of: "proxy.eu.corp.co.uk"), "corp.co.uk")
        XCTAssertFalse(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["other.co.uk"]).namesTheOrganization(of: "proxy.corp.co.uk"),
                       "co.uk is no organization")
        XCTAssertNil(NetworkFingerprint.organizationDomain(of: "a..example"))
    }

    func testAnEntryThatNamesDomainsAndServersNeedsBoth() {
        let both = TrustedNetwork(name: "vpn.xml", dnsServers: ["192.0.2.53"], domains: ["*.corp.example"])
        XCTAssertTrue(both.matches(office))
        XCTAssertFalse(both.matches(NetworkFingerprint(servers: ["198.51.100.53"], domains: ["eu.corp.example"])), "the domain alone")
        XCTAssertFalse(both.matches(NetworkFingerprint(servers: ["192.0.2.53"], domains: ["cafe.example"])), "the server alone")
        let domainsOnly = TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["*.corp.example"])
        XCTAssertTrue(domainsOnly.matches(NetworkFingerprint(servers: ["198.51.100.53"], domains: ["eu.corp.example"])))
        XCTAssertFalse(domainsOnly.matches(NetworkFingerprint(servers: [], domains: ["eu.corp.example"])), "a network with no server")
    }

    func testTheEffectiveListIsManagedThenCiscoThenUser() {
        let managed = ManagedTrustedNetworks(
            entries: [TrustedNetwork(name: "Corp", dnsServers: ["192.0.2.53"])], dropped: 0, allowsUserEntries: true
        )
        let imported = ImportedTrustedNetworks(
            entries: [TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["*.corp.example"], httpsProbe: probe)],
            profiles: 1, dropped: 0
        )
        let user = [TrustedNetwork(name: "Mine", dnsServers: ["192.0.2.53"])]
        XCTAssertEqual(TrustedNetworks.effective(managed: managed, imported: imported, user: user).map(\.source), [.managed, .cisco, .user])
        let noUsers = ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: false)
        XCTAssertEqual(
            TrustedNetworks.effective(managed: noUsers, imported: imported, user: user).map(\.source), [.cisco],
            "a profile that forbids the user's entries keeps Cisco's"
        )
    }

    func testAnEntryWithAProbeTrustsOnlyOnceItsProbePassed() throws {
        let pinned = SourcedTrustedNetwork(
            TrustedNetwork(name: "Office", dnsServers: ["192.0.2.53"], httpsProbe: probe), source: .user
        )
        let plain = SourcedTrustedNetwork(TrustedNetwork(name: "Fallback", dnsServers: ["192.0.2.53"]), source: .user)
        let key = try XCTUnwrap(pinned.probeKey)

        let pending = TrustedNetworks.evaluate([pinned], network: office, probes: [:])
        XCTAssertNil(pending.match, "no outcome yet: not trusted")
        XCTAssertEqual(pending.probesDue, [pinned])
        XCTAssertEqual(TrustedNetworks.evaluate([pinned], network: office, probes: [key: .passed]).match, pinned)
        for failed in [TrustedNetworkProbeOutcome.pinMismatch, .unreachable, .timeout] {
            let evaluation = TrustedNetworks.evaluate([pinned], network: office, probes: [key: failed])
            XCTAssertNil(evaluation.match, "\(failed)")
            XCTAssertTrue(evaluation.probesDue.isEmpty)
        }
        XCTAssertEqual(
            TrustedNetworks.evaluate([pinned, plain], network: office, probes: [key: .pinMismatch]).match, plain,
            "a failed probe passes over its entry, not the rest"
        )
        var edited = pinned
        edited.network.httpsProbe?.port = 8443
        XCTAssertEqual(
            TrustedNetworks.evaluate([edited], network: office, probes: [key: .passed]).probesDue, [edited],
            "an edited probe is a new probe"
        )
    }

    func testAnImportedEntryWithoutAPinNeverTrusts() {
        let unpinned = SourcedTrustedNetwork(TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["*.corp.example"]), source: .cisco)
        let evaluation = TrustedNetworks.evaluate([unpinned], network: office, probes: [:])
        XCTAssertNil(evaluation.match)
        XCTAssertTrue(evaluation.importedUnpinnedMatch, "it only informs the prompt")
        XCTAssertTrue(evaluation.probesDue.isEmpty)
    }

    func testTheDismissedListKeepsEachNetworkOnceAndTheNewestSixteen() {
        var list: [NetworkFingerprint] = []
        for index in 0..<20 {
            list = TrustedNetworks.dismissing(NetworkFingerprint(servers: ["192.0.2.\(index)"], domains: []), in: list)
        }
        XCTAssertEqual(list.count, 16)
        XCTAssertEqual(list.first?.servers, ["192.0.2.4"], "the oldest are dropped")
        list = TrustedNetworks.dismissing(NetworkFingerprint(servers: ["192.0.2.4"], domains: []), in: list)
        XCTAssertEqual(list.count, 16)
        XCTAssertEqual(list.last?.servers, ["192.0.2.4"], "dismissed again, it moves to the end, once")
        XCTAssertTrue(
            NetworkFingerprint(servers: ["a", "b"], domains: ["x"]).isSameNetwork(as: NetworkFingerprint(servers: ["b", "a"], domains: ["x"]))
        )
    }

    func testTheNewSettingsRoundTripThroughTheFileAndTheirCeilingsHold() throws {
        var config = ProxyConfig()
        config.dns.trustedNetworks = [TrustedNetwork(name: "Office", dnsServers: ["192.0.2.53"], domains: ["*.corp.example"], httpsProbe: probe)]
        config.dns.importCiscoTrustedNetworks = false
        config.dns.dismissedNetworks = [office]
        XCTAssertNil(config.resourceViolation())
        let encoded = try CanonicalJSON.encoder().encode(config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("conduit-tnd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        try encoded.write(to: url)
        let loaded = try ProxyConfigPersistence.loadMigrating(from: url, saveMigrated: false).config
        XCTAssertEqual(loaded.dns, config.dns)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "dnsImportCiscoTrustedNetworks")
        object.removeValue(forKey: "dnsDismissedNetworks")
        var networks = try XCTUnwrap(object["dnsTrustedNetworks"] as? [[String: Any]])
        var probeObject = try XCTUnwrap(networks[0]["httpsProbe"] as? [String: Any])
        probeObject.removeValue(forKey: "port")
        networks[0]["httpsProbe"] = probeObject
        object["dnsTrustedNetworks"] = networks
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let older = try ProxyConfigPersistence.loadMigrating(from: url, saveMigrated: false).config
        XCTAssertTrue(older.dns.importCiscoTrustedNetworks, "the import is on when the file names no value")
        XCTAssertEqual(older.dns.dismissedNetworks, [])
        XCTAssertEqual(older.dns.trustedNetworks.first?.httpsProbe?.port, 443)

        var pins = config
        pins.dns.trustedNetworks[0].httpsProbe?.certificateSHA256 = (0..<5).map { String(repeating: "\($0)", count: 64) }
        XCTAssertEqual(pins.resourceViolation(), DomainResourceViolation(.trustedNetworkProbePins, 4))
        var dismissed = config
        dismissed.dns.dismissedNetworks = Array(repeating: office, count: 17)
        XCTAssertEqual(dismissed.resourceViolation(), DomainResourceViolation(.dismissedNetworks, 16))
    }

    /// Decision 0058 item 12: off by default and when the file names no value; on, it survives the file.
    func testDNSFirstAfterWakeIsOffByDefaultAndRoundTripsThroughTheFile() throws {
        XCTAssertFalse(ProxyConfig().dns.trustedNetworkDNSFirstAfterWake, "off unless asked for")
        var config = ProxyConfig()
        config.dnsTrustedNetworkDNSFirstAfterWake = true
        let encoded = try CanonicalJSON.encoder().encode(config)
        let decoded = try CanonicalJSON.decoder().decode(ProxyConfig.self, from: encoded)
        XCTAssertTrue(decoded.dns.trustedNetworkDNSFirstAfterWake)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["dnsTrustedNetworkDNSFirstAfterWake"] as? Bool, true, "the flat key in config.json")
        object.removeValue(forKey: "dnsTrustedNetworkDNSFirstAfterWake")
        let older = try CanonicalJSON.decoder().decode(ProxyConfig.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(older.dns.trustedNetworkDNSFirstAfterWake, "absent from the file, it is off")
    }

    /// The profile's `TrustedNetworkDNSFirstAfterWake` wins over the setting; unset, the setting decides.
    func testTheProfileOverridesDNSFirstAfterWake() {
        let forcedOff = ManagedTrustedNetworksReader.read(FakeManagedPreferences([
            ManagedTrustedNetworksReader.dnsFirstAfterWakeKey: false,
        ]))
        XCTAssertEqual(forcedOff.dnsFirstAfterWake, false)
        let forcedOn = ManagedTrustedNetworksReader.read(FakeManagedPreferences([
            ManagedTrustedNetworksReader.dnsFirstAfterWakeKey: true,
            ManagedTrustedNetworksReader.trustedNetworksKey: "not a list",
        ]))
        XCTAssertEqual(forcedOn.dnsFirstAfterWake, true, "read even when the entries are refused")
        let silent = ManagedTrustedNetworksReader.read(FakeManagedPreferences())
        XCTAssertNil(silent.dnsFirstAfterWake)
        let notABool = ManagedTrustedNetworksReader.read(FakeManagedPreferences([
            ManagedTrustedNetworksReader.dnsFirstAfterWakeKey: "yes",
        ]))
        XCTAssertNil(notABool.dnsFirstAfterWake, "a value that is not a Boolean says nothing")

        let state = { (managed: Bool?) in NetworkTrustState(network: .none, match: nil, managedDNSFirstAfterWake: managed) }
        XCTAssertFalse(state(false).asksNetworkFirstAfterWake(setting: true))
        XCTAssertTrue(state(true).asksNetworkFirstAfterWake(setting: false))
        XCTAssertTrue(state(nil).asksNetworkFirstAfterWake(setting: true))
        XCTAssertFalse(state(nil).asksNetworkFirstAfterWake(setting: false))
    }
}

/// The orchestrator's trust coordinator: probes through `FakeTrustedNetworkProbe`, the prompt's state and its events.
final class NetworkTrustCoordinatorTests: XCTestCase {
    private static let pin = String(repeating: "cd", count: 32)
    private let office = NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp.example"])
    private let cafe = NetworkFingerprint(servers: ["198.51.100.53"], domains: ["cafe.example"])

    private func pinned(host: String = "tnd.corp.example") -> TrustedNetwork {
        TrustedNetwork(
            name: "Office", dnsServers: ["192.0.2.53"], domains: ["corp.example"],
            httpsProbe: TrustedNetworkProbe(host: host, certificateSHA256: [Self.pin])
        )
    }

    @RuntimeActor private func details(_ orchestrator: ProxyOrchestrator, _ name: String) -> [String] {
        orchestrator.eventLog.events.filter { $0.event == name }.map { $0.detail ?? "" }
    }

    @RuntimeActor private func settle(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @RuntimeActor private func orchestrator(user: [TrustedNetwork], probe: FakeTrustedNetworkProbe) -> ProxyOrchestrator {
        var config = ProxyConfig.testFixture()
        config.dns.trustedNetworks = user
        return ProxyOrchestrator(config: config, trustProbe: probe)
    }

    @RuntimeActor func testAPassingProbeTrustsTheNetwork() async {
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed])
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        XCTAssertNil(orchestrator.networkTrust.match, "not trusted before the probe ends")
        await settle { orchestrator.networkTrust.match != nil }
        XCTAssertEqual(orchestrator.networkTrust.match?.network.name, "Office")
        XCTAssertEqual(probe.recorded.map(\.resolvers), [["192.0.2.53"]], "resolved through the network's own servers, once")
        XCTAssertEqual(details(orchestrator, "network.trust_probe"), ["network=Office outcome=passed"])
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_changed"), ["network=Office source=user servers=1 domains=1"])
    }

    @RuntimeActor func testTheProfilesDNSFirstAfterWakeReachesTheForwardersState() async {
        let orchestrator = orchestrator(user: [], probe: FakeTrustedNetworkProbe([:]))
        XCTAssertNil(orchestrator.networkTrust.managedDNSFirstAfterWake)
        XCTAssertTrue(orchestrator.applyManagedTrustedNetworks(
            ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: true, dnsFirstAfterWake: true)
        ))
        XCTAssertEqual(orchestrator.networkTrust.managedDNSFirstAfterWake, true)
    }

    @RuntimeActor func testAPinMismatchOrATimeoutLeavesTheNetworkUntrusted() async {
        for outcome in [TrustedNetworkProbeOutcome.pinMismatch, .timeout, .unreachable] {
            let probe = FakeTrustedNetworkProbe(["tnd.corp.example": outcome])
            let orchestrator = orchestrator(user: [pinned()], probe: probe)
            orchestrator.applyNetworkFingerprint(office)
            await settle { !details(orchestrator, "network.trust_probe").isEmpty }
            XCTAssertNil(orchestrator.networkTrust.match, "\(outcome)")
            XCTAssertEqual(details(orchestrator, "network.trust_probe"), ["network=Office outcome=\(outcome.rawValue)"])
            XCTAssertTrue(details(orchestrator, "dns.trusted_network_changed").isEmpty)
        }
    }

    @RuntimeActor func testTheOutcomeIsHeldPerNetworkAndRunsAgainOnEachChange() async {
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed])
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        await settle { orchestrator.networkTrust.match != nil }
        orchestrator.applyNetworkFingerprint(office)
        var edited = orchestrator.config
        edited.dns.trustedNetworks[0].name = "Office renamed"
        orchestrator.config = edited
        XCTAssertEqual(probe.recorded.count, 1, "the same network keeps its outcome")

        orchestrator.applyNetworkFingerprint(cafe)
        XCTAssertNil(orchestrator.networkTrust.match)
        probe.set(.pinMismatch, for: "tnd.corp.example")
        orchestrator.applyNetworkFingerprint(office)
        XCTAssertNil(orchestrator.networkTrust.match, "back on the office, the old pass does not count")
        await settle { probe.recorded.count == 2 && details(orchestrator, "network.trust_probe").count == 2 }
        XCTAssertNil(orchestrator.networkTrust.match)
    }

    @RuntimeActor func testAnOutcomeThatLandsAfterANetworkChangeIsDropped() async {
        let probe = FakeTrustedNetworkProbe()
        probe.set(.passed, for: "tnd.corp.example", after: .milliseconds(200))
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        orchestrator.applyNetworkFingerprint(cafe)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(orchestrator.networkTrust.match)
        XCTAssertTrue(details(orchestrator, "network.trust_probe").isEmpty, "the café never ran the office's probe")
    }

    @RuntimeActor func testNoProbeEventCarriesAnAddressOrAHash() async {
        let probe = FakeTrustedNetworkProbe(["192.0.2.10": .pinMismatch])
        let orchestrator = orchestrator(user: [pinned(host: "192.0.2.10")], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        await settle { !details(orchestrator, "network.trust_probe").isEmpty }
        for event in orchestrator.eventLog.events {
            let detail = event.detail ?? ""
            XCTAssertFalse(detail.contains("192.0.2.") || detail.contains(Self.pin.prefix(8)), "\(event.event): \(detail)")
        }
    }

    @RuntimeActor func testAPinnedCiscoEntryTrustsOnceItsProbePassesAndAnUnpinnedOneNever() async {
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed])
        let orchestrator = orchestrator(user: [], probe: probe)
        orchestrator.applyImportedTrustedNetworks(ImportedTrustedNetworks(
            entries: [TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["corp.example"])], profiles: 1, dropped: 0
        ))
        orchestrator.applyNetworkFingerprint(office)
        XCTAssertNil(orchestrator.networkTrust.match)
        XCTAssertTrue(orchestrator.snapshot.networkTrust.importedUnpinnedMatch)
        XCTAssertTrue(probe.recorded.isEmpty)

        orchestrator.applyImportedTrustedNetworks(ImportedTrustedNetworks(
            entries: [TrustedNetwork(
                name: "vpn.xml", dnsServers: [], domains: ["corp.example"],
                httpsProbe: TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: [Self.pin])
            )],
            profiles: 1, dropped: 0
        ))
        await settle { orchestrator.networkTrust.match != nil }
        XCTAssertEqual(orchestrator.networkTrust.match?.source, .cisco)
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_changed"), ["network=vpn.xml source=cisco servers=1 domains=1"])
    }

    // MARK: - Prompt (item 11)

    @RuntimeActor private func claim(_ orchestrator: ProxyOrchestrator, name: String = "proxy.corp.example") -> TrustSuggestionClaim {
        orchestrator.networkTrustCoordinator.suggestionGate.withLockedValue { $0.claim(for: name) }
    }

    @RuntimeActor func testTheNetworkServerAnsweringRaisesThePromptOncePerNetworkChange() async throws {
        let orchestrator = orchestrator(user: [], probe: FakeTrustedNetworkProbe())
        XCTAssertEqual(claim(orchestrator), .none, "no fingerprint, no test")
        orchestrator.applyNetworkFingerprint(office)
        guard case .test(let generation, let servers) = claim(orchestrator) else { return XCTFail("the first refusal may test") }
        XCTAssertEqual(servers, ["192.0.2.53"])
        XCTAssertEqual(claim(orchestrator), .none, "never twice per network change")

        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .knows)
        XCTAssertTrue(orchestrator.snapshot.networkTrust.suggested)
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_suggested"), ["servers=1 domains=1 cisco=none outcome=shown"])

        orchestrator.applyNetworkFingerprint(cafe)
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested, "a network change takes the prompt down")
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .knows)
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested, "a test from the office does not raise it on the café")
        guard case .unrelated = claim(orchestrator) else { return XCTFail("the café names no domain of the proxies'") }
        guard case .test(_, let cafeServers) = claim(orchestrator, name: "proxy.cafe.example") else {
            return XCTFail("the new network may test once, for a name in its own domain")
        }
        XCTAssertEqual(cafeServers, ["198.51.100.53"])
    }

    @RuntimeActor func testNoAnswerRaisesNoPrompt() async {
        let orchestrator = orchestrator(user: [], probe: FakeTrustedNetworkProbe())
        orchestrator.applyNetworkFingerprint(office)
        guard case .test(let generation, _) = claim(orchestrator) else { return XCTFail("expected a test") }
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .noAnswer)
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested)
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_suggested"), ["servers=1 domains=1 cisco=none outcome=no_answer"])
    }

    @RuntimeActor func testNeverAndAProfileThatForbidsUserEntriesSuppressThePrompt() async {
        var config = ProxyConfig.testFixture()
        config.dns.dismissedNetworks = [NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp.example"])]
        let orchestrator = ProxyOrchestrator(config: config, trustProbe: FakeTrustedNetworkProbe())
        orchestrator.applyNetworkFingerprint(office)
        guard case .suppressed(let generation) = claim(orchestrator) else { return XCTFail("a dismissed network is suppressed") }
        XCTAssertEqual(claim(orchestrator), .none, "reported once per network change")
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .suppressed)
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .knows)
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested, "a dismissed network is never offered")

        let forbidding = ProxyOrchestrator(config: .testFixture(), trustProbe: FakeTrustedNetworkProbe())
        forbidding.applyManagedTrustedNetworks(ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: false))
        forbidding.applyNetworkFingerprint(office)
        guard case .suppressed = claim(forbidding) else { return XCTFail("AllowUserTrustedNetworks false suppresses it") }
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_suggested"), ["servers=1 domains=1 cisco=none outcome=suppressed"])
    }

    @RuntimeActor func testAProfileThatNowForbidsUserEntriesWithdrawsAnOfferAlreadyShown() async {
        let orchestrator = orchestrator(user: [], probe: FakeTrustedNetworkProbe())
        orchestrator.applyNetworkFingerprint(office)
        guard case .test(let generation, _) = claim(orchestrator) else { return XCTFail("expected a test") }
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .knows)
        XCTAssertTrue(orchestrator.snapshot.networkTrust.suggested)

        orchestrator.applyManagedTrustedNetworks(ManagedTrustedNetworks(entries: [], dropped: 0, allowsUserEntries: false))
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested, "its Trust would save an entry the runtime ignores")
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_suggested").last, "servers=1 domains=1 cisco=none outcome=suppressed")
    }

    @RuntimeActor func testNeverTakesTheRaisedPromptDownAndTrustReplacesIt() async {
        let orchestrator = orchestrator(user: [], probe: FakeTrustedNetworkProbe())
        orchestrator.applyImportedTrustedNetworks(ImportedTrustedNetworks(
            entries: [TrustedNetwork(name: "vpn.xml", dnsServers: [], domains: ["corp.example"])], profiles: 1, dropped: 0
        ))
        orchestrator.applyNetworkFingerprint(office)
        guard case .test(let generation, _) = claim(orchestrator) else { return XCTFail("expected a test") }
        orchestrator.networkTrustCoordinator.finishSuggestionTest(generation: generation, result: .knows)
        XCTAssertTrue(orchestrator.snapshot.networkTrust.suggested)

        var never = orchestrator.config
        never.dns.dismissedNetworks = TrustedNetworks.dismissing(office, in: [])
        orchestrator.config = never
        XCTAssertFalse(orchestrator.snapshot.networkTrust.suggested)
        XCTAssertEqual(details(orchestrator, "dns.trusted_network_suggested"), [
            "servers=1 domains=1 cisco=matched outcome=shown",
            "servers=1 domains=1 cisco=matched outcome=dismissed",
        ])

        let trusting = self.orchestrator(user: [], probe: FakeTrustedNetworkProbe())
        trusting.applyNetworkFingerprint(office)
        guard case .test(let second, _) = claim(trusting) else { return XCTFail("expected a test") }
        trusting.networkTrustCoordinator.finishSuggestionTest(generation: second, result: .knows)
        var trust = trusting.config
        trust.dns.trustedNetworks = [TrustedNetwork.trusting(office)].compactMap { $0 }
        trusting.config = trust
        XCTAssertEqual(trusting.networkTrust.match?.source, .user, "Trust adds an entry from the live fingerprint")
        XCTAssertFalse(trusting.snapshot.networkTrust.suggested)
    }

    @RuntimeActor func testAProbeStillRunningHoldsThePromptBack() async {
        let probe = FakeTrustedNetworkProbe()
        probe.set(.pinMismatch, for: "tnd.corp.example", after: .milliseconds(100))
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        XCTAssertEqual(claim(orchestrator), .none, "the entry may still trust it")
        await settle { !details(orchestrator, "network.trust_probe").isEmpty }
        guard case .test = claim(orchestrator) else { return XCTFail("a failed probe frees the claim") }
    }

    /// Another network can report the office's fingerprint, so a pass holds only until the path moves or the Mac
    /// wakes (decision 0058 item 9): the pin is what tells the two apart, and it has to be checked again.
    @RuntimeActor func testAWakeOrAPathChangeRunsThePinnedProbeAgainBeforeTheEntryTrusts() async {
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed])
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        await settle { orchestrator.networkTrust.match != nil }

        probe.set(.pinMismatch, for: "tnd.corp.example")
        await orchestrator.handleSystemWake()
        XCTAssertNil(orchestrator.networkTrust.match, "after a wake the old pass does not count")
        await settle { details(orchestrator, "network.trust_probe").count == 2 }
        XCTAssertEqual(probe.recorded.count, 2)
        XCTAssertNil(orchestrator.networkTrust.match, "the same fingerprint without the pinned certificate is not trusted")

        probe.set(.passed, for: "tnd.corp.example")
        orchestrator.invalidateNetworkPath(Self.wifi(gateway: "192.168.1.1"))
        XCTAssertEqual(probe.recorded.count, 2, "the first path has nothing to compare with")
        orchestrator.invalidateNetworkPath(Self.wifi(gateway: "10.0.0.1"))
        await settle { orchestrator.networkTrust.match != nil }
        XCTAssertEqual(probe.recorded.count, 3, "a moved path runs the probe again")
    }

    @RuntimeActor func testAProbeThatLandsAfterAWakeIsDropped() async {
        let probe = FakeTrustedNetworkProbe()
        probe.set(.passed, for: "tnd.corp.example", after: .milliseconds(200))
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        await settle { probe.recorded.count == 1 }
        probe.set(.pinMismatch, for: "tnd.corp.example")
        await orchestrator.handleSystemWake()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(orchestrator.networkTrust.match, "the pass from before the wake is not this network's")
        XCTAssertEqual(details(orchestrator, "network.trust_probe"), ["network=Office outcome=pin_mismatch"])
    }

    @RuntimeActor func testAReinstatedEntryOwnsItsOwnProbeInEitherCompletionOrder() async throws {
        for managed in [false, true] {
            for oldFirst in [true, false] {
                let entry = pinned()
                let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .timeout])
                let owner = orchestrator(user: [], probe: probe)
                let coordinator = owner.networkTrustCoordinator
                owner.applyNetworkFingerprint(office)
                func apply(_ entries: [TrustedNetwork]) {
                    if managed {
                        coordinator.apply(managed: ManagedTrustedNetworks(entries: entries, dropped: 0, allowsUserEntries: true))
                    } else {
                        coordinator.apply(user: entries, dismissed: [])
                    }
                }

                let releaseOld = probe.holdNext()
                defer { releaseOld() }
                apply([entry])
                let old = try XCTUnwrap(coordinator.probesRunning.values.first)
                await settle { probe.recorded.count == 1 }
                XCTAssertEqual(probe.recorded.count, 1, "Start the original probe before removing the entry (#453)")
                apply([])
                probe.set(.unreachable, for: "tnd.corp.example")
                let releaseNew = probe.holdNext()
                defer { releaseNew() }
                apply([entry])
                let current = try XCTUnwrap(coordinator.probesRunning.values.first)
                await settle { probe.recorded.count == 2 }
                XCTAssertEqual(probe.recorded.count, 2, "Restoring the same key must start a fresh probe (#453)")

                if oldFirst {
                    releaseOld()
                    await old.value
                    XCTAssertTrue(details(owner, "network.trust_probe").isEmpty, "A removed attempt cannot report for its replacement (#453)")
                    XCTAssertEqual(coordinator.probesRunning.values.first, current, "Keep the replacement registered until it returns (#453)")
                }
                releaseNew()
                await current.value
                if !oldFirst {
                    releaseOld()
                    await old.value
                }
                XCTAssertEqual(details(owner, "network.trust_probe"), ["network=Office outcome=unreachable"],
                               "Only the restored entry's outcome counts (decision 0058, #453, managed=\(managed), oldFirst=\(oldFirst))")
                XCTAssertNil(owner.networkTrust.match)
                XCTAssertTrue(coordinator.probesRunning.isEmpty)
            }
        }
    }

    @RuntimeActor func testRenamingAnEntryKeepsItsRunningProbe() async throws {
        var entry = pinned()
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed])
        let release = probe.holdNext()
        defer { release() }
        let owner = orchestrator(user: [entry], probe: probe)
        owner.applyNetworkFingerprint(office)
        let coordinator = owner.networkTrustCoordinator
        let running = try XCTUnwrap(coordinator.probesRunning.values.first)
        entry.name = "Renamed"
        coordinator.apply(user: [entry], dismissed: [])
        XCTAssertEqual(coordinator.probesRunning.values.first, running, "A rename keeps the same effective probe key (#453)")
        release()
        await running.value
        XCTAssertEqual(owner.networkTrust.match?.network.name, "Renamed")
        XCTAssertEqual(probe.recorded.count, 1)
    }

    /// The outcomes are bounded by the entries in effect: one for a removed probe is dropped, not kept.
    @RuntimeActor func testAnOutcomeForAProbeNoLongerConfiguredIsDropped() async {
        let probe = FakeTrustedNetworkProbe(["tnd.corp.example": .passed, "tnd2.corp.example": .passed])
        let orchestrator = orchestrator(user: [pinned()], probe: probe)
        orchestrator.applyNetworkFingerprint(office)
        await settle { orchestrator.networkTrust.match != nil }
        var edited = orchestrator.config
        edited.dns.trustedNetworks[0].httpsProbe?.host = "tnd2.corp.example"
        orchestrator.config = edited
        await settle { probe.recorded.count == 2 && orchestrator.networkTrust.match != nil }
        edited.dns.trustedNetworks[0].httpsProbe?.host = "tnd.corp.example"
        orchestrator.config = edited
        await settle { probe.recorded.count == 3 }
        XCTAssertEqual(probe.recorded.map(\.probe.host), ["tnd.corp.example", "tnd2.corp.example", "tnd.corp.example"],
                       "the first probe's outcome was dropped with its entry, so it runs again")
    }

    private static func wifi(gateway: String) -> NetworkPathState {
        NetworkPathState(
            status: .satisfied, interfaces: [.init(name: "en0", type: "wifi")], gateways: [gateway],
            supportsIPv4: true, supportsIPv6: true, supportsDNS: true
        )
    }
}

/// The system probe against loopback sockets: it never leaves the machine. A pinned TLS server would need a
/// certificate in the test, so the pass and mismatch paths are covered through `FakeTrustedNetworkProbe` above.
final class SystemTrustedNetworkProbeTests: XCTestCase {
    private let pins = [String(repeating: "ef", count: 32)]

    func testThePinIsTheLowercaseSHA256OfTheLeafDER() {
        XCTAssertEqual(
            SystemTrustedNetworkProbe.pin(ofCertificateDER: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testARefusedPortIsUnreachable() async throws {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(listener.localAddress?.port)
        try await listener.close()
        let outcome = await SystemTrustedNetworkProbe().probe(TrustedNetworkProbeRequest(
            probe: TrustedNetworkProbe(host: "127.0.0.1", port: port, certificateSHA256: pins), resolvers: []
        ))
        XCTAssertEqual(outcome, .unreachable)
    }

    func testAServerThatNeverAnswersTheHandshakeTimesOut() async throws {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        defer { listener.close(promise: nil) }
        let port = try XCTUnwrap(listener.localAddress?.port)
        let began = ContinuousClock.now
        let outcome = await SystemTrustedNetworkProbe().probe(TrustedNetworkProbeRequest(
            probe: TrustedNetworkProbe(host: "127.0.0.1", port: port, certificateSHA256: pins), resolvers: []
        ))
        XCTAssertEqual(outcome, .timeout)
        XCTAssertLessThan(began.duration(to: .now), .seconds(5), "the deadline holds")
    }

    /// A resolver that never answers must not hold the first answer back until the deadline, which would leave the
    /// handshake no time and fail a reachable, pinned server.
    func testASilentResolverDoesNotHoldBackAnotherResolversAnswer() async throws {
        let answering = try await FakeSplitDNSServer.start(domain: "tnd.corp.example", ip: "192.0.2.10")
        let port = answering.port
        let silent = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "::1", port: port).get()
        let began = ContinuousClock.now
        let address = await SystemTrustedNetworkProbe.resolve(
            "tnd.corp.example", through: ["::1", "127.0.0.1"], port: UInt16(port), until: began.advanced(by: .seconds(3))
        )
        let took = began.duration(to: .now)
        await silent.closeForTest()
        await answering.stop()
        XCTAssertEqual(address, "192.0.2.10")
        XCTAssertLessThan(took, .seconds(1), "the silent resolver's exchange ends with the first answer")
    }

    func testAHostNoResolverAnswersForIsUnreachable() async throws {
        let outcome = await SystemTrustedNetworkProbe().probe(TrustedNetworkProbeRequest(
            probe: TrustedNetworkProbe(host: "tnd.corp.example", certificateSHA256: pins), resolvers: []
        ))
        XCTAssertEqual(outcome, .unreachable, "no resolver, no address")
    }
}
