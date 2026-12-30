// SPDX-License-Identifier: Apache-2.0
import XCTest
import ConduitShared
@testable import ConduitControl
@testable import ConduitRuntime
@testable import ProxyControlBridge
@testable import ProxyKernel

/// The network's fingerprint and the matched trusted network on the control snapshot (decision 0058): absent when none,
/// round-trips at its widest, and refused past its caps.
final class ControlNetworkTrustTests: XCTestCase {
    func testTheCapsAreTheReaders() {
        XCTAssertEqual(ControlNetworkTrust.maxServers, TrustedNetwork.maximumServers)
        XCTAssertEqual(ControlNetworkTrust.maxDomains, TrustedNetwork.maximumDomains)
    }

    @RuntimeActor func testTheWidestFingerprintRoundTripsAndNoneIsAbsent() async throws {
        let stamp = ControlRuntimeStamp(
            incarnation: RuntimeServiceFixtures.incarnation(1),
            presentationRevision: try XCTUnwrap(ControlPresentationRevision(rawValue: 9)),
            configRevision: try XCTUnwrap(ControlConfigRevision(rawValue: 2)),
            lifecycleRevision: try XCTUnwrap(ControlLifecycleRevision(rawValue: 5))
        )
        var kernel = ProxyOrchestratorSnapshot(tunnelDNSOverrideStatus: .notNeeded)
        let empty = try RuntimeSnapshotControlProjection.snapshot(
            kernel, stamp: stamp, profileName: "Work", collectionRevisions: ControlCollectionRevisions()
        )
        XCTAssertFalse(String(decoding: try RuntimeWireSize.encode(empty), as: UTF8.self).contains("networkTrust"))

        let label = String(repeating: "a", count: 63)
        let domains = (0..<8).map { "\($0)\(label.dropFirst()).\(label).\(label).\(String(repeating: "x", count: 61))" }
        let servers = (0..<4).map { "2001:db8:ffff:ffff:ffff:ffff:ffff:ff0\($0)" }
        let id = UUID()
        kernel.networkTrust = NetworkTrustDisplay(
            network: NetworkFingerprint(servers: servers, domains: domains), matchedID: id, matchedSource: .managed
        )
        let full = try RuntimeSnapshotControlProjection.snapshot(
            kernel, stamp: stamp, profileName: "Work", collectionRevisions: ControlCollectionRevisions()
        )
        XCTAssertEqual(full.networkTrust, ControlNetworkTrust(servers: servers, domains: domains, matchedID: id, matchedSource: .managed))
        let encoded = try RuntimeWireSize.encode(full)
        XCTAssertEqual(try ControlRuntimeCodec.makeDecoder().decode(ControlRuntimeSnapshot.self, from: encoded), full)
        XCTAssertLessThan(encoded.count - (try RuntimeWireSize.bytes(of: empty)), RuntimeServiceProfile.latestSnapshotBytes / 16)
    }

    @RuntimeActor func testThePromptAndTheCiscoMatchRoundTripAndAreAbsentWhenFalse() async throws {
        let stamp = ControlRuntimeStamp(
            incarnation: RuntimeServiceFixtures.incarnation(1),
            presentationRevision: try XCTUnwrap(ControlPresentationRevision(rawValue: 9)),
            configRevision: try XCTUnwrap(ControlConfigRevision(rawValue: 2)),
            lifecycleRevision: try XCTUnwrap(ControlLifecycleRevision(rawValue: 5))
        )
        var kernel = ProxyOrchestratorSnapshot(tunnelDNSOverrideStatus: .notNeeded)
        let id = UUID()
        kernel.networkTrust = NetworkTrustDisplay(
            network: NetworkFingerprint(servers: ["192.0.2.53"], domains: ["corp.example"]), matchedID: id, matchedSource: .cisco
        )
        let plain = try RuntimeSnapshotControlProjection.snapshot(
            kernel, stamp: stamp, profileName: "Work", collectionRevisions: ControlCollectionRevisions()
        )
        XCTAssertEqual(plain.networkTrust.matchedSource, .cisco)
        let plainText = String(decoding: try RuntimeWireSize.encode(plain), as: UTF8.self)
        XCTAssertFalse(plainText.contains("suggested") || plainText.contains("ciscoMatched"), "false is absent")

        kernel.networkTrust.matchedID = nil
        kernel.networkTrust.matchedSource = nil
        kernel.networkTrust.suggested = true
        kernel.networkTrust.importedUnpinnedMatch = true
        let prompt = try RuntimeSnapshotControlProjection.snapshot(
            kernel, stamp: stamp, profileName: "Work", collectionRevisions: ControlCollectionRevisions()
        )
        XCTAssertEqual(prompt.networkTrust.suggested, true)
        XCTAssertEqual(prompt.networkTrust.ciscoMatched, true)
        let encoded = try RuntimeWireSize.encode(prompt)
        XCTAssertEqual(try ControlRuntimeCodec.makeDecoder().decode(ControlRuntimeSnapshot.self, from: encoded), prompt)
    }

    func testAFingerprintPastItsCapsIsRefused() {
        let over = ControlNetworkTrust(servers: (0..<5).map { "10.0.0.\($0)" }, domains: [], matchedID: nil, matchedSource: nil)
        XCTAssertThrowsError(try JSONEncoder().encode(over))
        let json = Data(#"{"servers":[],"domains":["a","b","c","d","e","f","g","h","i"]}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(ControlNetworkTrust.self, from: json))
    }

    func testTrustCurrentNetworkNamesTheEntryForTheFirstDomainOrAFixedName() {
        let office = TrustedNetwork.trusting(NetworkFingerprint(servers: ["10.0.0.53"], domains: ["corp.example", "lab.corp.example"]))
        XCTAssertEqual(office?.name, "corp.example")
        XCTAssertEqual(office?.dnsServers, ["10.0.0.53"])
        XCTAssertEqual(office?.domains, ["corp.example", "lab.corp.example"])
        XCTAssertNil(office?.problem)
        XCTAssertEqual(
            TrustedNetwork.trusting(NetworkFingerprint(servers: ["192.0.2.1"], domains: []))?.name, TrustedNetwork.unnamed,
            "the name reaches events and the log, so it never carries the server's address (decision 0058)"
        )
        XCTAssertNil(TrustedNetwork.trusting(.none), "no fingerprint, nothing to trust")
    }
}
