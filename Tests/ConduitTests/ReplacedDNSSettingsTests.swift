// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ConduitShared
@testable import PlatformMac
@testable import ProxyKernel

/// Decision 0082, item 9: a Mac that an older version left on 127.0.0.1 gets the DNS servers it had, in every location.
final class ReplacedDNSSettingsTests: XCTestCase {
    private let loopback: [String: NetworkSettingValue] = ["ServerAddresses": .list(["127.0.0.1"])]
    private var stateDirectory: URL!
    private var journal: PlatformStateJournal!
    private var locations: FakeNetworkLocationStore!
    private var helper: RecordingPrivilegeClient!

    override func setUpWithError() throws {
        try super.setUpWithError()
        stateDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("replaced-dns-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        journal = PlatformStateJournal(fileURL: stateDirectory.appendingPathComponent("platform-state.json"))
        locations = NetworkLocationFixture.store()
        helper = RecordingPrivilegeClient()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: stateDirectory)
        super.tearDown()
    }

    private func recovery(_ journal: PlatformStateJournal? = nil) -> LocationSettingsRecovery {
        LocationSettingsRecovery(store: locations, journal: journal ?? self.journal, emit: { _ in })
    }

    private func replaced(
        journal: PlatformStateJournal? = nil, legacySnapshotFile: URL? = nil,
        liveness: @escaping @Sendable (Int) -> LoopbackLiveness = { _ in .notLive }, pause: @escaping @Sendable (TimeInterval) -> Void = { _ in }
    ) -> ReplacedDNSSettings {
        ReplacedDNSSettings(settings: recovery(journal), privilegeClient: helper, journal: journal ?? self.journal,
                            legacySnapshotFile: legacySnapshotFile, resolverLiveness: liveness, relayRecheckPause: pause)
    }

    /// What an older version did at a DNS Start: record the servers, then write 127.0.0.1.
    private func replaceDNS(in location: String = NetworkLocationFixture.home) throws {
        let active = try locations.snapshot().activeLocationID
        locations.edit { $0.activeLocationID = location }
        try recovery().apply(kind: .dns, desired: loopback, config: ProxyConfig())
        locations.edit { $0.activeLocationID = active }
    }

    private func packed(_ value: [String: NetworkSettingValue]) throws -> [String: String] {
        ["networkSettings": String(decoding: try CanonicalJSON.encoder().encode(value), as: UTF8.self)]
    }

    private func dns(_ index: Int) throws -> [String: NetworkSettingValue] { try locations.snapshot().services[index].dns }

    // MARK: - Restore

    func testEveryLocationGetsItsServersBackWhicheverIsActive() throws {
        let before = try locations.snapshot()
        try replaceDNS(in: NetworkLocationFixture.home)
        // An older version moved with the location; a crash leaves both recorded.
        try journal.recordNetworkState(
            surface: .systemDNS, locationID: NetworkLocationFixture.office, serviceID: before.services[1].serviceID,
            prior: try packed(before.services[1].dns), applied: try packed(loopback),
            maximumRecords: 8
        )
        locations.edit { $0.services[1].dns = loopback }
        XCTAssertEqual(try dns(0), loopback)
        XCTAssertEqual(try dns(1), loopback)

        XCTAssertEqual(replaced().restore(), .restored)
        XCTAssertEqual(try locations.snapshot(), before)
        XCTAssertEqual(replaced().restore(), .nothingRecorded, "the next start has nothing to do")
    }

    func testARestoreThatIsRefusedKeepsTheRecordAndCountsTheServicesOnTheRelay() throws {
        try replaceDNS()
        locations.refuseWrites(true)
        guard case .remaining(_, loopbackServices: 1) = replaced().restore() else { return XCTFail("one service still uses the relay") }
        XCTAssertEqual(try dns(0), loopback)
        XCTAssertTrue(replaced().hasRecords)

        locations.refuseWrites(false)
        XCTAssertEqual(replaced().restore(), .restored)
        XCTAssertEqual(try dns(0), ["ServerAddresses": .list(["192.0.2.1"])])
    }

    func testServersSomebodySetSinceAreKept() throws {
        try replaceDNS()
        let own: [String: NetworkSettingValue] = ["ServerAddresses": .list(["192.0.2.99"])]
        locations.edit { $0.services[0].dns = own }
        XCTAssertEqual(replaced().restore(), .restored)
        XCTAssertEqual(try dns(0), own)
    }

    func testAnUnrecordedServiceOnTheLoopbackAddressIsReportedAndLeft() throws {
        try replaceDNS()
        locations.edit { $0.services[1].dns = loopback }
        XCTAssertEqual(replaced().restore(), .restored)
        XCTAssertEqual(try dns(1), loopback, "it may be the user's own resolver")
        guard case .remaining(recordsKept: 0, let residue) = replaced().releaseReading() else { return XCTFail("the service is named") }
        XCTAssertEqual(residue.map(\.serviceID), [try locations.snapshot().services[1].serviceID])
    }

    func testAMacThatNeverHadItsDNSReplacedIsNotTouched() throws {
        locations.edit { $0.services[0].dns = loopback }
        let before = try locations.snapshot()
        XCTAssertEqual(replaced().restore(), .nothingRecorded)
        XCTAssertEqual(try locations.snapshot(), before)
        XCTAssertEqual(locations.committedWrites, 0)
        XCTAssertTrue(helper.commands.isEmpty)
    }

    func testAMachineWithoutLocationsHasNothingToPutBack() {
        let none = ReplacedDNSSettings(settings: nil, privilegeClient: helper, journal: journal)
        XCTAssertEqual(none.restore(), .nothingRecorded)
        XCTAssertEqual(none.releaseReading(), .released)
        XCTAssertEqual(none.recoverAtLaunch(logger: nil), .nothingToDo(.nothingRecorded))
    }

    // MARK: - The 0.1.x snapshot

    /// 0.1.1 crashed with DNS pointed at the relay and the user upgraded: the servers exist only in `saved-dns.json`. A record without a
    /// location cannot say which location it belongs to, so the leftover goes and the service follows its network's DNS.
    func testTheLegacySnapshotIsImportedOnceAndItsLeftoverCleared() throws {
        let legacy = stateDirectory.appendingPathComponent("saved-dns.json")
        try JSONEncoder().encode(LegacyDNSSnapshot(savedAt: .now, interfaces: ["Wi-Fi": ["192.0.2.1"]])).write(to: legacy)
        locations.edit { $0.services[0].dns = loopback }

        XCTAssertEqual(replaced(legacySnapshotFile: legacy).recoverAtLaunch(logger: nil), .restored(.ownerGone(.portRefused(witness: .noStatus))))
        XCTAssertEqual(try dns(0), [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "removed after a successful import")
        XCTAssertFalse(replaced().hasRecords)
    }

    func testLegacySnapshotIsRefusedWhenTheJournalIsUnreadable() throws {
        let legacy = stateDirectory.appendingPathComponent("saved-dns.json")
        try JSONEncoder().encode(LegacyDNSSnapshot(savedAt: .now, interfaces: ["Wi-Fi": ["9.9.9.9"]])).write(to: legacy)
        try Data("not json".utf8).write(to: stateDirectory.appendingPathComponent("platform-state.json"))
        let corrupt = PlatformStateJournal(fileURL: stateDirectory.appendingPathComponent("platform-state.json"))

        XCTAssertFalse(corrupt.importLegacyDNSSnapshot(at: legacy))
        XCTAssertEqual(corrupt.fileState, .unreadable, "the journal is left as it was")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testLegacySnapshotIsKeptWhenTheJournalCannotBeWritten() throws {
        let legacy = stateDirectory.appendingPathComponent("saved-dns.json")
        try JSONEncoder().encode(LegacyDNSSnapshot(savedAt: .now, interfaces: ["Wi-Fi": ["9.9.9.9"]])).write(to: legacy)
        // A directory that cannot be created: a path under a regular file.
        let blocker = stateDirectory.appendingPathComponent("blocker")
        let unwritable = PlatformStateJournal(fileURL: blocker.appendingPathComponent("dir/platform-state.json"))
        XCTAssertEqual(unwritable.fileState, .absent)
        try Data().write(to: blocker) // Fail the write only, after the initial read.

        XCTAssertFalse(unwritable.importLegacyDNSSnapshot(at: legacy))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path), "the last copy of the resolvers stays")
    }

    func testLegacySnapshotDoesNotOverrideAJournalThatKnowsTheSurface() throws {
        let legacy = stateDirectory.appendingPathComponent("saved-dns.json")
        try JSONEncoder().encode(LegacyDNSSnapshot(savedAt: .now, interfaces: ["Wi-Fi": ["9.9.9.9"]])).write(to: legacy)
        journal.recordPrior(surface: .systemDNS, scope: "Wi-Fi", value: ["servers": "192.168.1.1"])

        XCTAssertFalse(journal.importLegacyDNSSnapshot(at: legacy))
        XCTAssertEqual(journal.prior(surface: .systemDNS, scope: "Wi-Fi"), .wasPresent(["servers": "192.168.1.1"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path), "left alone when not imported")
    }

    // MARK: - Launch recovery

    func testLaunchRecoveryDecidesOwnershipFromTheRelayWitnessFirst() throws {
        struct Case {
            var first: DNSRelayStatus?
            var second: DNSRelayStatus?
            var probe: LoopbackLiveness
            var expected: LaunchRecoveryOutcome
        }
        let cases = [
            Case(first: .relaying(targetPort: 5053, target: .refused), second: .relaying(targetPort: 5053, target: .refused),
                 probe: .inconclusive, expected: .restored(.ownerGone(.relayTargetRefused))),
            Case(first: .relaying(targetPort: 5053, target: .refused), second: .relaying(targetPort: 5053, target: .answered),
                 probe: .inconclusive, expected: .declinedLiveListener(.relayTargetAnswered)),
            Case(first: .relaying(targetPort: 5053, target: .refused), second: .relaying(targetPort: 5054, target: .answered),
                 probe: .notLive, expected: .declinedLiveListener(.relayTargetAnswered)),
            Case(first: .relaying(targetPort: 5053, target: .refused), second: .relaying(targetPort: 5054, target: .refused),
                 probe: .inconclusive, expected: .declinedInconclusiveProbe(witness: .refusalUnconfirmed)),
            Case(first: .relaying(targetPort: 5053, target: .refused), second: nil,
                 probe: .notLive, expected: .restored(.ownerGone(.portRefused(witness: .refusalUnconfirmed)))),
            Case(first: .relaying(targetPort: 5053, target: .answered), second: nil,
                 probe: .notLive, expected: .declinedLiveListener(.relayTargetAnswered)),
            Case(first: .relaying(targetPort: 5053, target: .silent), second: nil,
                 probe: .inconclusive, expected: .declinedInconclusiveProbe(witness: .targetSilent)),
            Case(first: .notRunning, second: nil, probe: .notLive, expected: .restored(.ownerGone(.portRefused(witness: .relayNotRunning)))),
            Case(first: .notRunning, second: nil, probe: .inconclusive, expected: .declinedInconclusiveProbe(witness: .relayNotRunning)),
            Case(first: nil, second: nil, probe: .inconclusive, expected: .declinedInconclusiveProbe(witness: .noStatus)),
        ]
        for testCase in cases {
            let journal = PlatformStateJournal(fileURL: stateDirectory.appendingPathComponent("platform-state-\(UUID().uuidString).json"))
            locations = NetworkLocationFixture.store()
            try recovery(journal).apply(kind: .dns, desired: loopback, config: ProxyConfig())
            let helper = RecordingPrivilegeClient()
            self.helper = helper
            helper.relayStatus = testCase.first
            let pauses = LockedLog<TimeInterval>()
            let settings = replaced(journal: journal, liveness: { _ in testCase.probe }, pause: { delay in
                pauses.append(delay)
                helper.relayStatus = testCase.second
            })
            XCTAssertEqual(settings.recoverAtLaunch(logger: nil), testCase.expected, "\(testCase)")
            let refusedFirst = testCase.first == .relaying(targetPort: 5053, target: .refused)
            XCTAssertEqual(pauses.values, refusedFirst ? [ReplacedDNSSettings.relayRefusalRecheckDelay] : [], "only a refusal is read twice: \(testCase)")
        }
    }

    func testAProbeDecisionNamesWhyTheWitnessDidNotDecide() throws {
        let cases: [(DNSRelayStatus?, LoopbackLiveness, String)] = [
            (nil, .notLive, "platform.launch_recovery_restored surface=systemDNS stale=false evidence=port_refused witness=no_status"),
            (.notRunning, .live, "platform.launch_recovery_declined surface=systemDNS reason=live_listener evidence=port_answered witness=relay_not_running"),
            (.relaying(targetPort: 5053, target: .silent), .notLive,
             "platform.launch_recovery_restored surface=systemDNS stale=false evidence=port_refused witness=target_silent"),
        ]
        for (status, probe, expected) in cases {
            let journal = PlatformStateJournal(fileURL: stateDirectory.appendingPathComponent("platform-state-\(UUID().uuidString).json"))
            locations = NetworkLocationFixture.store()
            try recovery(journal).apply(kind: .dns, desired: loopback, config: ProxyConfig())
            helper.relayStatus = status
            let event = LaunchRecovery.event(for: replaced(journal: journal, liveness: { _ in probe }).recoverAtLaunch(logger: nil), surface: .systemDNS)
            XCTAssertEqual("\(event.event) \(event.detail ?? "")", expected)
        }
    }

    func testAThrowingWitnessFallsBackToTheProbe() throws {
        try replaceDNS()
        helper = RecordingPrivilegeClient(error: PrivilegeClientError.communicationFailed("no helper"))
        XCTAssertEqual(replaced(liveness: { _ in .inconclusive }).recoverAtLaunch(logger: nil),
                       .declinedInconclusiveProbe(witness: .helperUnavailable))
    }

    func testLaunchRecoveryLeavesASlowSessionAlone() throws {
        let port = Int.random(in: 17000..<18000)
        let silent = createUDPSocket(port: port)
        guard silent >= 0 else { throw XCTSkip("Could not bind a silent socket on port \(port)") }
        defer { close(silent) }
        try replaceDNS()
        let settings = replaced(liveness: { _ in DNSLiveness.ask(port: port, timeoutMilliseconds: 50) })

        XCTAssertEqual(settings.recoverAtLaunch(logger: nil), .declinedInconclusiveProbe(witness: .noStatus),
                       "a timed-out probe is no evidence the session is gone")
        XCTAssertEqual(try dns(0), loopback)
        XCTAssertTrue(settings.hasRecords, "the next DNS Start or launch retries from the records")
    }

    /// Decision 0041: a target the helper's relay finds refused twice means the relay is an orphan, so recovery stops it on every path that
    /// acts on that verdict, not only the one that ends in a restore.
    func testAWitnessedRefusalStopsTheRelayWhateverTheRestoreEndsIn() throws {
        let refused = DNSRelayStatus.relaying(targetPort: 5053, target: .refused)
        try replaceDNS()
        helper.relayStatus = refused
        XCTAssertEqual(replaced(liveness: { _ in .inconclusive }).recoverAtLaunch(logger: nil), .restored(.ownerGone(.relayTargetRefused)))
        XCTAssertEqual(helper.commands(matching: .stopDNSRelay).count, 1)

        try replaceDNS()
        helper = RecordingPrivilegeClient()
        helper.relayStatus = .relaying(targetPort: 5053, target: .answered)
        XCTAssertEqual(replaced(liveness: { _ in .inconclusive }).recoverAtLaunch(logger: nil), .declinedLiveListener(.relayTargetAnswered))
        XCTAssertTrue(helper.commands(matching: .stopDNSRelay).isEmpty, "a live session keeps its relay")

        let file = stateDirectory.appendingPathComponent("corrupt.json")
        try Data("not json".utf8).write(to: file)
        helper = RecordingPrivilegeClient()
        helper.relayStatus = refused
        let unreadable = replaced(journal: PlatformStateJournal(fileURL: file), liveness: { _ in .inconclusive })
        guard case .failed = unreadable.recoverAtLaunch(logger: nil) else { return XCTFail("an unreadable journal fails the recovery") }
        XCTAssertNotEqual(try dns(0), loopback, "the leftover settings were cleared")
        XCTAssertEqual(helper.commands(matching: .stopDNSRelay).count, 1, "and the relay they pointed at was stopped")
    }

    // MARK: - Liveness

    func testDNSLivenessReportsAClosedPortAsRefused() throws {
        let port = Int.random(in: 17000..<18000)
        let fd = createUDPSocket(port: port)
        guard fd >= 0 else { throw XCTSkip("Could not bind a socket on port \(port)") }
        close(fd)

        XCTAssertEqual(DNSLiveness.ask(port: port, timeoutMilliseconds: 2_000), .notLive)
    }

    private func createUDPSocket(port: Int) -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { close(fd); return -1 }
        return fd
    }
}
