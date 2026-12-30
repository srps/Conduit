// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

/// Resolver files are written by the helper and carry no prior value, so the
/// journal's `resolverFile` surface holds one scope per domain this app wrote
/// and a released marker once a teardown ran to completion. A host whose user
/// has turned resolver management *off* reads those to tell our file from one
/// the user maintains by hand for the same domain (#13), which the file's
/// presence alone cannot.
final class DNSManagerOwnershipTests: XCTestCase {

    private var journalDirectory: URL!
    private var journal: PlatformStateJournal!
    private var recording: RecordingPrivilegeClient!

    override func setUpWithError() throws {
        try super.setUpWithError()
        journalDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dns-ownership-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true)
        journal = PlatformStateJournal(fileURL: journalDirectory.appendingPathComponent("platform-state.json"))
        recording = RecordingPrivilegeClient()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: journalDirectory)
        journalDirectory = nil
        journal = nil
        recording = nil
        super.tearDown()
    }

    private func makeManager() -> DNSManager {
        DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path, journal: journal)
    }

    private func makeConfig() -> ProxyConfig {
        var config = ProxyConfig.testFixture()
        config.dnsEntries = [
            DomainDNSEntry(domain: "corp.example", servers: ["10.1.1.1"], enabled: true)
        ]
        return config
    }

    func testHasManagedStateFollowsApplyAndClear() throws {
        let manager = makeManager()
        XCTAssertFalse(manager.hasManagedState(), "nothing written yet")

        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)
        XCTAssertTrue(manager.hasManagedState())

        try manager.clear(config: makeConfig(), logger: nil)
        XCTAssertFalse(manager.hasManagedState(), "every file removed, surface released")
    }

    func testEntryAndInterceptWritersBothMarkTheSurface() throws {
        var config = makeConfig()
        config.transparentProxyEnabled = true
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.cursor.sh", enabled: true)]

        let entries = makeManager()
        try entries.applyEntryFiles(config: config, logger: nil)
        XCTAssertTrue(entries.hasManagedState())
        try entries.clear(config: config, logger: nil)

        let intercepts = makeManager()
        try intercepts.applyInterceptFiles(config: config, forwarderPort: 5053, logger: nil)
        XCTAssertTrue(intercepts.hasManagedState())
    }

    /// A removal that failed leaves a file of ours on disk. Releasing the
    /// marker anyway would stop the next teardown from retrying it.
    func testFailedRemovalKeepsTheSurfaceOwned() throws {
        let manager = makeManager()
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)
        recording.failingDomains = ["corp.example"]

        XCTAssertThrowsError(try manager.clear(config: makeConfig(), logger: nil))
        XCTAssertTrue(manager.hasManagedState(), "the file is still there and still ours")
    }

    private func removedDomains() -> [String] {
        recording.commands.filter { $0.0 == .removeDNS }.compactMap(\.1.first)
    }

    /// Every teardown derives its domains from the *current* config. A domain
    /// edited out of the config file by hand is still ours on disk, and the
    /// journal is what names it.
    func testClearRemovesRecordedDomainsTheConfigNoLongerNames() throws {
        let manager = makeManager()
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)

        var edited = makeConfig()
        edited.dnsEntries = []
        try manager.clear(config: edited, logger: nil)

        XCTAssertEqual(removedDomains(), ["corp.example"])
        XCTAssertFalse(manager.hasManagedState())
    }

    /// The hosts guard `clear` on `isCleared`, so it has to see a recorded
    /// domain the config no longer names or the guard skips the file.
    func testIsClearedSeesARecordedDomainStillOnDisk() throws {
        let manager = makeManager()
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)
        try "nameserver 10.1.1.1".write(
            to: journalDirectory.appendingPathComponent("corp.example"),
            atomically: true,
            encoding: .utf8
        )

        var edited = makeConfig()
        edited.dnsEntries = []
        XCTAssertFalse(manager.isCleared(config: edited), "the recorded file is on disk")
    }

    /// A removal that failed keeps its record, so the next teardown retries
    /// it even if the config has moved on — and only then is the surface
    /// released.
    func testFailedRemovalIsRetriedByTheNextClear() throws {
        let manager = makeManager()
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)
        recording.failingDomains = ["corp.example"]
        XCTAssertThrowsError(try manager.clear(config: makeConfig(), logger: nil))
        XCTAssertTrue(manager.hasManagedState())

        recording.failingDomains = []
        var edited = makeConfig()
        edited.dnsEntries = []
        try manager.clear(config: edited, logger: nil)

        XCTAssertEqual(removedDomains(), ["corp.example", "corp.example"], "retried from the journal alone")
        XCTAssertFalse(manager.hasManagedState())
    }

    private func makeTwoDomainConfig() -> ProxyConfig {
        var config = makeConfig()
        config.dnsEntries.append(DomainDNSEntry(domain: "internal.example", servers: ["10.2.2.2"]))
        return config
    }

    /// The writers fail fast. Claiming the whole batch before the first write
    /// would leave a never-written domain journaled after an early failure,
    /// and the switch-off teardown would then delete a file the user keeps
    /// under that name. A domain is claimed one write at a time.
    func testEarlyWriteFailureClaimsOnlyTheDomainsAttempted() throws {
        let client = RecordingPrivilegeClient(error: PrivilegeClientError.timedOut("lost reply"))
        let manager = DNSManager(privilegeClient: client, resolverDirectory: journalDirectory.path, journal: journal)
        XCTAssertThrowsError(try manager.apply(config: makeTwoDomainConfig(), logger: nil, vpnConnected: true))

        let reopened = PlatformStateJournal(fileURL: journal.fileURL)
        XCTAssertEqual(reopened.scopes(for: .resolverFile), ["corp.example"], "only the first write could have landed")
        let cleanup = DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path, journal: reopened)
        try cleanup.clearRecorded(configs: [makeConfig()], logger: nil)
        XCTAssertEqual(removedDomains(), ["corp.example"], "internal.example is not ours to remove")
    }

    func testRefusalLeavesAnUntouchedForeignResolverAloneAfterReopen() throws {
        let config = makeConfig()
        let foreign = "nameserver 192.0.2.2\nsearch home.example\n"
        try writeResolverFile("corp.example", foreign)
        let machine = FakeMachine(resolverDirectory: journalDirectory)
        let manager = DNSManager(privilegeClient: machine, resolverDirectory: journalDirectory.path, journal: journal)
        machine.privilege.failingDomains = ["corp.example"]
        XCTAssertThrowsError(try manager.apply(config: config, logger: nil, vpnConnected: true))
        XCTAssertFalse(manager.hasManagedState(), "refusal before execution does not confer ownership (#443)")

        machine.privilege.failingDomains = []
        let next = DNSManager(privilegeClient: machine, resolverDirectory: journalDirectory.path,
                              journal: PlatformStateJournal(fileURL: journal.fileURL))
        try next.clearRecorded(configs: [config], logger: nil)
        XCTAssertTrue(machine.privilege.commands(matching: .removeDNS).isEmpty)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), foreign)

        try next.applyEntryFiles(config: config, logger: nil)
        XCTAssertTrue(next.hasManagedState())
        try next.clearRecorded(configs: [config], logger: nil)
        XCTAssertNil(machine.resolverFile(for: "corp.example"))
    }

    func testRefusalOfARewritePreservesEarlierOwnershipButDropsANewInterceptClaim() throws {
        let manager = makeManager()
        var config = makeInterceptConfig()
        config.transparentProxyEnabled = true
        try manager.applyEntryFiles(config: config, logger: nil)
        recording.atLoginwindow = true
        XCTAssertThrowsError(try manager.applyEntryFiles(config: config, logger: nil))
        XCTAssertThrowsError(try manager.applyInterceptFiles(config: config, forwarderPort: 5053, logger: nil))
        XCTAssertEqual(PlatformStateJournal(fileURL: journal.fileURL).scopes(for: .resolverFile), ["corp.example"])
        recording.atLoginwindow = false
        try manager.clearRecorded(configs: [config], logger: nil)
        XCTAssertEqual(removedDomains(), ["corp.example"])
    }

    func testTheHelperCannotWriteUntilTheClaimIsDurable() throws {
        let manager = makeManager()
        XCTAssertEqual(journal.fileState, .absent)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: journalDirectory.path)
        XCTAssertThrowsError(try manager.applyEntryFiles(config: makeConfig(), logger: nil))
        XCTAssertTrue(recording.commands.isEmpty, "a file without a durable scope would be stranded on restart (#443)")
        XCTAssertFalse(manager.hasManagedState(), "a failed save cannot turn the next attempt into a rewrite")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journalDirectory.path)
        try manager.applyEntryFiles(config: makeConfig(), logger: nil)
        XCTAssertEqual(recording.commands(matching: .applyDNS).count, 1)
        XCTAssertEqual(PlatformStateJournal(fileURL: journal.fileURL).scopes(for: .resolverFile), ["corp.example"])
    }

    private struct ResolverWrite: PrivilegeClient {
        let run: @Sendable () throws -> Void
        func execute(_ operation: PrivilegedOperation, values: [String]) throws {
            XCTAssertEqual(operation, .applyDNS)
            try run()
        }
        func dnsRelayStatus() throws -> DNSRelayStatus? { nil }
    }

    func testAnUnwritableRollbackCannotGiveTheNextProcessAnUnchangedResolver() throws {
        let directory = try XCTUnwrap(journalDirectory)
        let foreign = "nameserver 192.0.2.2"
        try writeResolverFile("corp.example", foreign)
        let refusing = ResolverWrite {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            throw PrivilegeClientError.refused(.unauthorized, "refused before execution")
        }
        let manager = DNSManager(privilegeClient: refusing, resolverDirectory: directory.path, journal: journal)
        XCTAssertThrowsError(try manager.applyEntryFiles(config: makeConfig(), logger: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let reopened = PlatformStateJournal(fileURL: journal.fileURL)
        XCTAssertTrue(reopened.hasRecords(for: .resolverFile), "the refusal could not be saved")
        let machine = FakeMachine(resolverDirectory: directory)
        let cleanup = DNSManager(privilegeClient: machine, resolverDirectory: directory.path, journal: reopened)
        try cleanup.clearRecorded(configs: [makeConfig()], logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), foreign)
        XCTAssertTrue(machine.privilege.commands.isEmpty)
        XCTAssertFalse(cleanup.hasManagedState(), "the stale claim was settled without deleting the original (#443)")
    }

    func testInPlaceWriteThroughSymlinkRemainsRecoverableAfterReopen() throws {
        let directory = try XCTUnwrap(journalDirectory)
        let target = directory.appendingPathComponent("prior")
        let name = directory.appendingPathComponent("corp.example")
        try Data("nameserver 192.0.2.123\nsearch private.example\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: name, withDestinationURL: target)
        let contents = Data("nameserver 10.1.1.1\n".utf8)
        let fallback = ResolverWrite {
            // Like the AppleScript fallback's shell redirection, this leaves
            // the link itself untouched while replacing its target's bytes.
            let file = try FileHandle(forWritingTo: name)
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: contents)
            try file.close()
        }
        let manager = DNSManager(privilegeClient: fallback, resolverDirectory: directory.path, journal: journal)
        try manager.applyEntryFiles(config: makeConfig(), logger: nil)
        XCTAssertEqual(try Data(contentsOf: target), contents)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: name.path), target.path)
        let machine = FakeMachine(resolverDirectory: directory)
        let cleanup = DNSManager(privilegeClient: machine, resolverDirectory: directory.path,
                                 journal: PlatformStateJournal(fileURL: journal.fileURL))
        try cleanup.clearRecorded(configs: [], logger: nil)
        XCTAssertEqual(machine.privilege.commands(matching: .removeDNS), [["corp.example"]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: name.path))
        XCTAssertEqual(try Data(contentsOf: target), contents, "remove the resolver name only (#443)")
        XCTAssertFalse(cleanup.hasManagedState())
    }

    func testAWriteInterruptedAfterChangingTheFileRemainsRecoverable() throws {
        let directory = try XCTUnwrap(journalDirectory)
        try writeResolverFile("corp.example", "nameserver 192.0.2.2")
        let interrupted = ResolverWrite {
            try Data("nameserver 10.".utf8).write(to: directory.appendingPathComponent("corp.example"))
            throw PrivilegeClientError.executionFailed("partial write")
        }
        let manager = DNSManager(privilegeClient: interrupted, resolverDirectory: directory.path, journal: journal)
        XCTAssertThrowsError(try manager.applyEntryFiles(config: makeConfig(), logger: nil))
        let machine = FakeMachine(resolverDirectory: directory)
        let cleanup = DNSManager(privilegeClient: machine, resolverDirectory: directory.path,
                                 journal: PlatformStateJournal(fileURL: journal.fileURL))
        try cleanup.clearRecorded(configs: [], logger: nil)
        XCTAssertEqual(machine.privilege.commands(matching: .removeDNS), [["corp.example"]])
        XCTAssertNil(machine.resolverFile(for: "corp.example"))
    }

    /// With the switch off, a configured domain we never wrote is the user's:
    /// `clearRecorded` works from the journal alone, unlike `clear`.
    func testClearRecordedLeavesConfiguredDomainsNeverWrittenAlone() throws {
        let manager = makeManager()
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)

        try manager.clearRecorded(configs: [makeConfig()], logger: nil)
        XCTAssertEqual(removedDomains(), ["corp.example"])
        XCTAssertFalse(manager.hasManagedState())

        try manager.clearRecorded(configs: [makeConfig()], logger: nil)
        XCTAssertEqual(removedDomains(), ["corp.example"], "nothing recorded, nothing removed")
    }

    private func corruptJournal() throws {
        try Data("{ truncated".utf8).write(to: journalDirectory.appendingPathComponent("platform-state.json"))
    }

    func testUnreadableJournalWithholdsNewResolverWrites() throws {
        try corruptJournal()
        let manager = makeManager()
        XCTAssertThrowsError(try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true))
        XCTAssertThrowsError(try manager.applyEntryFiles(config: makeConfig(), logger: nil))
        var interceptConfig = makeInterceptConfig()
        interceptConfig.dns.transparentProxyEnabled = true
        XCTAssertThrowsError(try manager.applyInterceptFiles(config: interceptConfig, forwarderPort: 5053, logger: nil))
        XCTAssertTrue(recording.commands.isEmpty)
        XCTAssertEqual(try Data(contentsOf: journalDirectory.appendingPathComponent("platform-state.json")), Data("{ truncated".utf8))
    }

    private func writeResolverFile(_ domain: String, _ contents: String) throws {
        try contents.write(to: journalDirectory.appendingPathComponent(domain), atomically: true, encoding: .utf8)
    }

    /// An unreadable journal reads as empty, and "nothing recorded" is the
    /// one answer that strands — but removing every configured domain would
    /// delete a file the user keeps under a name we also configure. The file
    /// itself is the evidence: our exact contents are ours, anything else is
    /// somebody else's.
    func testUnreadableJournalRecoversOwnershipFromTheFilesThemselves() throws {
        try corruptJournal()
        try writeResolverFile("corp.example", "nameserver 10.1.1.1\n")
        try writeResolverFile("internal.example", "nameserver 192.168.1.1\nsearch home.arpa\n")
        let manager = makeManager()

        XCTAssertTrue(manager.hasManagedState(), "cannot say what we changed, so assume the worst")
        try manager.clearRecorded(configs: [makeTwoDomainConfig()], logger: nil)

        XCTAssertEqual(removedDomains(), ["corp.example"], "internal.example has contents we never write")
        XCTAssertTrue(manager.hasManagedState(), "corrupt evidence remains suspect until repaired")
    }

    /// No matching files can be removed, but cannot justify overwriting a
    /// corrupt journal that may describe another surface's settings.
    func testUnreadableJournalWithNothingOfOursPreservesUnknownState() throws {
        try corruptJournal()
        let manager = makeManager()

        try manager.clearRecorded(configs: [makeConfig()], logger: nil)

        XCTAssertTrue(removedDomains().isEmpty)
        XCTAssertTrue(manager.hasManagedState(), "the unreadable disk journal remains intact")
    }

    /// One save can edit the entries and turn the switch off together. With
    /// the journal unreadable, the scan has only the configs to go on, so the
    /// caller passes the previous one too and both sets of files are judged.
    func testUnreadableJournalScanCoversThePreviousConfig() throws {
        try corruptJournal()
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        try writeResolverFile("internal.example", "nameserver 10.2.2.2")
        try writeResolverFile("renamed.example", "nameserver 10.3.3.3")
        let manager = makeManager()

        var renamed = makeConfig()
        renamed.dnsEntries = [DomainDNSEntry(domain: "renamed.example", servers: ["10.3.3.3"])]
        try manager.clearRecorded(configs: [makeTwoDomainConfig(), renamed], logger: nil)

        XCTAssertEqual(Set(removedDomains()), ["corp.example", "internal.example", "renamed.example"])
    }

    /// Adopting a file records it, so a removal that then fails is retried by
    /// the next teardown from in-memory evidence — even once the config has
    /// moved on and no longer names the domain. Corrupt disk evidence stays intact.
    func testUnreadableJournalAdoptionMakesAFailedRemovalRetryable() throws {
        try corruptJournal()
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()
        recording.failingDomains = ["corp.example"]

        XCTAssertThrowsError(try manager.clearRecorded(configs: [makeConfig()], logger: nil))
        XCTAssertTrue(manager.hasManagedState(), "the failed domain stays recorded")

        recording.failingDomains = []
        var movedOn = makeConfig()
        movedOn.dnsEntries = []
        try manager.clearRecorded(configs: [movedOn], logger: nil)

        XCTAssertEqual(removedDomains(), ["corp.example", "corp.example"], "retried from retained in-memory evidence")
        XCTAssertTrue(manager.hasManagedState(), "the unreadable disk journal remains intact")
    }

    private func makeInterceptConfig() -> ProxyConfig {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.cursor.sh")]
        return config
    }

    func testUpgradeRetriesOnlyUnreadableInterceptionsAfterCleaningAReadableSibling() throws {
        var config = makeInterceptConfig()
        config.dnsInterceptRules += ["ready.example", "foreign.example", "missing.example"].map { DNSInterceptRule(pattern: "*.\($0)") }
        let contents = "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)"
        try writeResolverFile("cursor.sh", contents)
        try writeResolverFile("ready.example", contents)
        try writeResolverFile("foreign.example", "nameserver 192.0.2.1")
        let path = journalDirectory.appendingPathComponent("cursor.sh").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { XCTAssertNoThrow(try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)) }

        let first = makeManager().recoverLegacyOwnership(
            configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil
        )
        let event = LaunchRecovery.event(for: first, surface: .resolverFile)
        XCTAssertEqual(event.event, "platform.launch_recovery_failed", "An incomplete scan must remain retryable after a sibling was removed (#445).")
        XCTAssertTrue(event.detail?.contains("cursor.sh") == true, "Identify the resolver that could not be read (#445).")
        XCTAssertEqual(removedDomains(), ["ready.example"], "Only a confirmed match authorizes removal (#445).")
        XCTAssertFalse(journal.hasRecords(for: .resolverFile), "A pending inspection cannot authorize removal (#445).")
        XCTAssertFalse(journal.knowsSurfaceIsIdle(.resolverFile), "Uninspected names still need recovery (#445).")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        // The user replaced a previously inspected file. A retry has no claim on it.
        try writeResolverFile("foreign.example", contents)
        let reopened = DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path,
                                  journal: PlatformStateJournal(fileURL: journal.fileURL))
        let second = reopened.recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil)
        guard case .adoptedLegacyFiles(let adoption) = second else { return XCTFail("Resume incomplete adoption on reopen (#445): \(second)") }
        XCTAssertEqual(adoption.adopted, ["cursor.sh"])
        XCTAssertTrue(adoption.removed)
        XCTAssertEqual(removedDomains(), ["ready.example", "cursor.sh"], "Never rescan a previously judged name (#445).")
        XCTAssertEqual(reopened.recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil),
                       .nothingToDo(.alreadySettled))
    }

    func testManagedUpgradeRetainsReadableMatchesAndRetriesOnlyOutstandingInspectionsAtSwitchOff() throws {
        var config = makeInterceptConfig()
        config.dnsInterceptRules.append(DNSInterceptRule(pattern: "*.blocked.example"))
        let contents = "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)"
        try writeResolverFile("cursor.sh", contents)
        try writeResolverFile("blocked.example", contents)
        let path = journalDirectory.appendingPathComponent("blocked.example").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { XCTAssertNoThrow(try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)) }
        let first = makeManager().recoverLegacyOwnership(
            configs: [config], configFilePredatesLaunch: true, resolversManaged: true, logger: nil
        )
        guard case .failed = first else { return XCTFail("Report an incomplete scan even when a sibling was adopted (#445).") }
        XCTAssertEqual(journal.scopes(for: .resolverFile), ["cursor.sh"], "Retain the positive match without granting authority over the unreadable file (#445).")
        let reopened = DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path,
                                  journal: PlatformStateJournal(fileURL: journal.fileURL))
        XCTAssertThrowsError(try reopened.clearRecorded(configs: [config], logger: nil))
        XCTAssertEqual(removedDomains(), ["cursor.sh"])
        XCTAssertTrue(reopened.hasManagedState(), "The marker must survive removal of the last readable sibling (#445).")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try reopened.clearRecorded(configs: [config], logger: nil)
        XCTAssertEqual(removedDomains(), ["cursor.sh", "blocked.example"])
        XCTAssertFalse(reopened.hasManagedState())
    }

    func testRestoringAccessAfterRemovingARuleDoesNotGiveThePendingNameOwnership() throws {
        let config = makeInterceptConfig()
        try writeResolverFile("cursor.sh", "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)")
        try journal.recordResolverScan(adopted: [], pending: ["cursor.sh"])
        let reopened = DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path,
                                  journal: PlatformStateJournal(fileURL: journal.fileURL))
        let outcome = reopened.recoverLegacyOwnership(configs: [makeConfig()], configFilePredatesLaunch: true, resolversManaged: false, logger: nil)
        guard case .adoptedLegacyFiles(let scan) = outcome else { return XCTFail("Recheck the file after the rule was removed (#445).") }
        XCTAssertEqual(scan.unjudged, ["cursor.sh"], "A pending name alone cannot identify our old intercept file (#445).")
        XCTAssertTrue(removedDomains().isEmpty)
        XCTAssertFalse(reopened.hasManagedState())
    }

    func testUnwritableJournalCannotSettleAnUpgradeScanInMemory() throws {
        let config = makeInterceptConfig()
        try writeResolverFile("cursor.sh", "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)")
        journal.recordPrior(surface: .systemProxy, scope: "Wi-Fi", value: nil)
        func launch() -> LaunchRecoveryOutcome {
            makeManager().recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: journalDirectory.path)
        defer { XCTAssertNoThrow(try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journalDirectory.path)) }
        guard case .failed = launch() else { return XCTFail("Report the failed adoption write so the scan can retry (#445).") }
        XCTAssertTrue(removedDomains().isEmpty, "Save the scan before clearing a match (#445).")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: journalDirectory.path)
        guard case .adoptedLegacyFiles = launch() else { return XCTFail("Retry after journal writes are restored (#445).") }
        XCTAssertEqual(removedDomains(), ["cursor.sh"])
    }

    func testDirectoryDenialCannotSettleAnEmptyUpgradeScan() throws {
        let config = makeInterceptConfig()
        let root = journalDirectory.appendingPathComponent("resolvers")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)".write(
            to: root.appendingPathComponent("cursor.sh"), atomically: true, encoding: .utf8
        )
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        defer { XCTAssertNoThrow(try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)) }
        func launch() -> LaunchRecoveryOutcome {
            DNSManager(privilegeClient: recording, resolverDirectory: root.path, journal: PlatformStateJournal(fileURL: journal.fileURL))
                .recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil)
        }
        guard case .failed = launch() else { return XCTFail("Directory denial is not a confirmed absence (#445).") }
        XCTAssertTrue(removedDomains().isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        guard case .adoptedLegacyFiles(let adoption) = launch() else { return XCTFail("Retry after traversal is restored (#445).") }
        XCTAssertTrue(adoption.removed)
        XCTAssertEqual(removedDomains(), ["cursor.sh"])
    }

    /// An install upgraded from a release without per-domain records has a
    /// readable journal that has never seen this surface, files that release
    /// wrote, and — because turning the switch off did not remove them — a
    /// switch that may already be off. The first launch of this release
    /// removes the files only this app writes: an intercept file names this
    /// app's own forwarder port. An entry file holds `nameserver` lines a
    /// user could have written by hand for the same domain, so with no record
    /// it is left alone. The surface is settled so this never runs again.
    func testUpgradeWithTheSwitchOffRemovesOnlyUnambiguouslyOurFilesOnce() throws {
        journal.recordPrior(surface: .systemProxy, scope: "Wi-Fi", value: ["webEnabled": "0"])
        let config = makeInterceptConfig()
        try writeResolverFile("cursor.sh", "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)")
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()

        let outcome = manager.recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil)

        XCTAssertEqual(removedDomains(), ["cursor.sh"], "the entry file's contents are not evidence of ours")
        guard case .adoptedLegacyFiles(let adoption) = outcome else { return XCTFail("adopted: \(outcome)") }
        XCTAssertEqual(adoption.adopted, ["cursor.sh"])
        XCTAssertTrue(adoption.removed)
        XCTAssertFalse(manager.hasManagedState(), "settled as released")
        XCTAssertTrue(journal.hasRecords(for: .systemProxy), "other surfaces untouched")

        XCTAssertEqual(
            manager.recoverLegacyOwnership(configs: [config], configFilePredatesLaunch: true, resolversManaged: false, logger: nil),
            .nothingToDo(.alreadySettled)
        )
        XCTAssertEqual(removedDomains(), ["cursor.sh"], "never a second time")
    }

    /// A user's own entry file with the very line this app would write for
    /// the same domain survives the upgrade with the switch off — and is
    /// named in the log, because an earlier release may have written it and
    /// only the user can tell.
    func testUpgradeWithTheSwitchOffLeavesAMatchingEntryFileAloneAndNamesIt() throws {
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()
        let log = RecordingLogSink()

        let outcome = manager.recoverLegacyOwnership(configs: [makeConfig()], configFilePredatesLaunch: true, resolversManaged: false, logger: log)
        try manager.clearRecorded(configs: [makeConfig()], logger: log)

        XCTAssertTrue(removedDomains().isEmpty)
        XCTAssertFalse(manager.hasManagedState())
        let report = Self.adoptionReport(outcome)
        XCTAssertNotNil(report, "the scan reports what it did")
        XCTAssertTrue(report?.contains("1 entry file(s) for configured domains left in place") == true, report ?? "")
        XCTAssertTrue(report?.contains("corp.example") == true, "names the file: \(report ?? "")")
    }

    /// With the switch on the start path adopts a matching entry file, so
    /// the report must not send the user to delete what is about to be a
    /// live override.
    func testUpgradeWithTheSwitchOnNamesEntryFilesWithoutAskingForTheirRemoval() throws {
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()
        let log = RecordingLogSink()

        let outcome = manager.recoverLegacyOwnership(configs: [makeConfig()], configFilePredatesLaunch: true, resolversManaged: true, logger: log)

        let report = Self.adoptionReport(outcome)
        XCTAssertTrue(report?.contains("corp.example") == true, "still named: \(report ?? "")")
        XCTAssertTrue(report?.contains("next proxy start takes over") == true, report ?? "")
        XCTAssertFalse(report?.contains("remove them") == true, report ?? "")
    }

    /// An entry file that is absent, or one the scan judged as an intercept
    /// file, is not reported as left in place.
    func testUpgradeReportsNoEntryFilesWhenNoneAreOnDisk() throws {
        let log = RecordingLogSink()
        let manager = makeManager()

        let outcome = manager.recoverLegacyOwnership(configs: [makeConfig()], configFilePredatesLaunch: true, resolversManaged: false, logger: log)

        let report = Self.adoptionReport(outcome)
        XCTAssertNotNil(report)
        XCTAssertFalse(report?.contains("left in place") == true, report ?? "")
    }

    /// With the switch still on, the legacy intercept file is the start
    /// path's to manage: recorded now, removed by the next stop or quit.
    func testUpgradeWithTheSwitchOnRecordsLegacyFilesWithoutRemovingThem() throws {
        let config = makeInterceptConfig()
        try writeResolverFile("cursor.sh", "nameserver 127.0.0.1\nport \(config.dnsForwarderPort)")
        let manager = makeManager()

        guard case .adoptedLegacyFiles(let adoption) = manager.recoverLegacyOwnership(
            configs: [config], configFilePredatesLaunch: true, resolversManaged: true, logger: nil
        ) else { return XCTFail("the legacy intercept file is adopted") }
        XCTAssertFalse(adoption.removed)

        XCTAssertTrue(removedDomains().isEmpty)
        XCTAssertEqual(journal.scopes(for: .resolverFile), ["cursor.sh"])
        XCTAssertTrue(manager.hasManagedState())
    }

    /// A fresh install has no config file, so nothing an older release could
    /// have written: the surface is settled without judging a single file, and
    /// a user's own resolver file with the same `nameserver` line this app
    /// would write survives every later stop, quit, and idle switch-off.
    func testFreshInstallNeverJudgesTheUsersFiles() throws {
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()

        XCTAssertEqual(
            manager.recoverLegacyOwnership(configs: [makeConfig()], configFilePredatesLaunch: false, resolversManaged: false, logger: nil),
            .nothingToDo(.freshInstall)
        )
        XCTAssertFalse(manager.hasManagedState(), "the host would not even call")

        // The switch turned on and off again with every runtime stopped: no
        // writer ran, so the switch-off action finds nothing recorded.
        try manager.clearRecorded(configs: [makeConfig()], logger: nil)

        XCTAssertTrue(removedDomains().isEmpty, "the user's identical file survives")
    }

    /// A start that finds its entry files already in place skips the write
    /// through the `isApplied` gate; the record must not be skipped with it,
    /// or a later switch-off has nothing to go on.
    func testAStartThatFindsItsFilesInPlaceRecordsThem() throws {
        try writeResolverFile("corp.example", "nameserver 10.1.1.1")
        let manager = makeManager()
        XCTAssertTrue(manager.isApplied(config: makeConfig(), vpnConnected: true), "the gate would skip the write")

        manager.adoptAppliedFiles(config: makeConfig(), vpnConnected: true)

        XCTAssertEqual(journal.scopes(for: .resolverFile), ["corp.example"])
        try manager.clearRecorded(configs: [makeConfig()], logger: nil)
        XCTAssertEqual(removedDomains(), ["corp.example"])
    }

    /// Without a journal there is no ownership to report, and the daemon and
    /// the other tests construct the manager that way.
    func testNoJournalMeansNoManagedState() throws {
        let manager = DNSManager(privilegeClient: recording, resolverDirectory: journalDirectory.path)
        try manager.apply(config: makeConfig(), logger: nil, vpnConnected: true)
        XCTAssertFalse(manager.hasManagedState())
    }

    /// The scan's report travels in the outcome: the host emits the event
    /// first and logs the report from it.
    private static func adoptionReport(_ outcome: LaunchRecoveryOutcome) -> String? {
        guard case .adoptedLegacyFiles(let adoption) = outcome else { return nil }
        return adoption.report
    }

    // MARK: One file, two owners (#450)

    private let entryContents = "nameserver 10.1.1.1"
    private let interceptContents = "nameserver 127.0.0.1\nport 49152"

    /// `corp.example` is both an entry and an intercept rule, and `cursor.sh` a rule alone. The fake writes the files it is asked for.
    private func makeSharedDomain(rule: String = "*.corp.example") -> (DNSManager, FakeMachine, ProxyConfig) {
        let machine = FakeMachine(resolverDirectory: journalDirectory.appendingPathComponent("resolver", isDirectory: true))
        var config = makeConfig()
        config.transparentProxyEnabled = true
        config.dnsInterceptRules = [DNSInterceptRule(pattern: rule), DNSInterceptRule(pattern: "*.cursor.sh")]
        let manager = DNSManager(privilegeClient: machine, resolverDirectory: machine.resolverDirectory.path, journal: journal)
        return (manager, machine, config)
    }

    func testASharedDomainIsTheInterceptsWhileServedAndTheEntrysAfterwards() throws {
        let (manager, machine, config) = makeSharedDomain()
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), entryContents)

        try manager.refreshInterceptFiles(config: config, interceptPort: 49_152, forwarderRunning: true, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), interceptContents)
        XCTAssertTrue(manager.isApplied(config: config, vpnConnected: true), "the entry has nothing left to write")

        try manager.clearEntryFiles(config: config, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), interceptContents, "a VPN drop leaves the intercept's file")
        XCTAssertFalse(manager.entryFilesPresent(config: config), "which is no entry file left behind")
        try manager.applyEntryFiles(config: config, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), interceptContents, "and so does the reconnect")

        try manager.refreshInterceptFiles(config: config, interceptPort: nil, forwarderRunning: false, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), entryContents, "DNS stopped, so the entry has it back")
        XCTAssertNil(machine.resolverFile(for: "cursor.sh"))
    }

    func testAnInterceptThatEndsWithTheVPNDownLeavesNoFile() throws {
        let (manager, machine, config) = makeSharedDomain()
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        try manager.refreshInterceptFiles(config: config, interceptPort: 49_152, forwarderRunning: true, logger: nil)
        try manager.clearEntryFiles(config: config, logger: nil)
        try manager.refreshInterceptFiles(config: config, interceptPort: nil, forwarderRunning: false, logger: nil)
        XCTAssertNil(machine.resolverFile(for: "corp.example"))
    }

    func testDisablingTheRuleGivesTheFileBackInTheReconcile() throws {
        let (manager, machine, config) = makeSharedDomain()
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        try manager.refreshInterceptFiles(config: config, interceptPort: 49_152, forwarderRunning: true, logger: nil)
        var edited = config
        edited.dnsInterceptRules[0].enabled = false
        try manager.reconcile(old: config, new: edited, logger: nil, vpnConnected: true)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), entryContents)
        XCTAssertEqual(machine.resolverFile(for: "cursor.sh"), interceptContents, "the other rule keeps its file")
    }

    func testAProxyStopKeepsOnlyTheInterceptsDNSStillServes() throws {
        let (manager, machine, config) = makeSharedDomain(rule: "*.other.example")
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        try manager.refreshInterceptFiles(config: config, interceptPort: 49_152, forwarderRunning: true, logger: nil)
        try manager.clear(config: config, keepingIntercepts: true, logger: nil)
        XCTAssertNil(machine.resolverFile(for: "corp.example"))
        XCTAssertEqual(machine.resolverFile(for: "cursor.sh"), interceptContents)
        XCTAssertTrue(manager.hasManagedState(), "the kept files stay recorded")

        try manager.clear(config: config, logger: nil)
        XCTAssertNil(machine.resolverFile(for: "cursor.sh"), "a full teardown keeps nothing")
        XCTAssertFalse(manager.hasManagedState())
    }

    /// The resolver compares domains without case, so two spellings are one shared domain.
    func testASharedDomainSpelledInTwoCasesHasOneOwner() throws {
        let (manager, machine, config) = makeSharedDomain(rule: "*.Corp.Example")
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        try manager.refreshInterceptFiles(config: config, interceptPort: 49_152, forwarderRunning: true, logger: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: machine.resolverDirectory.path).count, 2)
        XCTAssertEqual(machine.resolverFile(for: "Corp.Example"), interceptContents)
        try manager.refreshInterceptFiles(config: config, interceptPort: nil, forwarderRunning: false, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), entryContents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: machine.resolverDirectory.path).count, 1)
    }

    /// With no forwarder up, the sweep at a proxy start must not take the entry file `apply` has just written.
    func testTheStartsInterceptSweepLeavesTheEntryFile() throws {
        let (manager, machine, config) = makeSharedDomain()
        try manager.apply(config: config, logger: nil, vpnConnected: true)
        try manager.refreshInterceptFiles(config: config, interceptPort: nil, forwarderRunning: false, logger: nil)
        XCTAssertEqual(machine.resolverFile(for: "corp.example"), entryContents)
    }
}
