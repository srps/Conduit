// SPDX-License-Identifier: Apache-2.0
import Foundation
import ConduitShared
import PlatformMac
import ProxyKernel
import RuntimeEvents
import XCTest
@testable import ConduitRuntime

/// Interleavings of a workflow's physical steps with newer intent (decisions 0015, 0025, 0027 and 0032). The store's file access is
/// wrapped so one step parks its worker thread until the test releases it. The test admits Stop or Start while that step is parked,
/// then checks the typed outcome. The files are the fake's in-memory bytes, and the scratch state root is held for the lease only.
///
/// A claim revoked before replacement writes nothing. A replacement that started finishes its read-back and reports it.
final class ConfigurationWorkflowPhaseTests: XCTestCase {
    /// The physical step a test parks. `read` is any configuration read, including the pre-read a replacement makes before its claim is
    /// checked. `replace` is the write itself, which is reached only after its claim check passed.
    private enum Step: Equatable {
        case read
        case replace
    }

    /// Delegates to the fake, and parks the worker at the armed step until the test releases it. Counts replacements that were made.
    private final class ParkingFiles: StateFileAccessing, @unchecked Sendable {
        private let inner: FakeStateFileAccess

        init(files: [String: Data] = [:]) {
            inner = FakeStateFileAccess(files: files)
        }

        private let condition = NSCondition()
        private var armed: Step?
        private var parked = false
        private var released = false
        private(set) var replacements = 0

        func arm(_ step: Step) {
            condition.withLock {
                armed = step
                parked = false
                released = false
            }
        }

        /// Waits, bounded, until the worker is parked at its step. Returns false if it never reached one.
        func waitUntilParked() async -> Bool {
            for _ in 0..<400 {
                if condition.withLock({ parked }) { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }

        func release() {
            condition.withLock {
                released = true
                condition.broadcast()
            }
        }

        private func park(_ step: Step) {
            condition.withLock {
                guard armed == step else { return }
                armed = nil
                parked = true
                condition.broadcast()
                while !released { condition.wait() }
                parked = false
            }
        }

        func readConfigurationFile(_ file: StateRootFile, limit: Int) -> Result<Data, ConfigurationFileError> {
            park(.read)
            return inner.readConfigurationFile(file, limit: limit)
        }

        func replaceConfigurationFile(_ file: StateRootFile, bytes: Data) -> Result<Void, ConfigurationFileWriteError> {
            park(.replace)
            condition.withLock { replacements += 1 }
            return inner.replaceConfigurationFile(file, bytes: bytes)
        }

        func entryPresence(_ file: StateRootFile) -> Result<Bool, ConfigurationPresenceError> {
            inner.entryPresence(file)
        }
    }

    @RuntimeActor private func scratchSession() throws -> (StateRootSession, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pm-workflow-phase-\(UUID().uuidString)", isDirectory: true)
        return (try acquireScratchStateRoot(.isolated(stateDirectory: directory)), directory)
    }

    @RuntimeActor private func workflow(_ session: StateRootSession, files: ParkingFiles, work: PlatformWork) -> RuntimeConfigurationWorkflow {
        let store = ConfigurationStore(session: session, access: files, work: work)
        return RuntimeConfigurationWorkflow(store: store, incarnation: ControlHostIncarnation(rawValue: UUID()), startupAllowsMissing: true)
    }

    /// At the same revision, a failed restore changes the Stop's obligation from off to on. Check on both sides of the physical claim.
    @RuntimeActor func testAKeptStopRevokesOnlyAnUnclaimedDisableAndKeepsTheEnableOwed() async throws {
        for step in [Step.read, .replace] {
            let (session, directory) = try scratchSession()
            defer {
                if releaseScratchStateRoot(session) == .released { removeScratch([directory]) }
            }
            // A legacy platform key makes the store verify the sidecar before its last claim. The ordinary runtime
            // pre-read is inside the claimed replacement, too late to witness revocation.
            var runtime = GenericDefaults.shared.makeConfig()
            runtime.dnsForwarderEnabled = true
            let bytes = try ProxyConfigPersistence.stagedFileData(for: runtime)
            var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            object["manageSystemProxy"] = true
            let files = ParkingFiles(files: [
                session.environment.configFile.path: try JSONSerialization.data(withJSONObject: object),
                session.environment.platformConfigFile.path: try PlatformConfigPersistence.stagedData(for: PlatformIntegrationConfig()),
            ])
            let workflow = workflow(session, files: files, work: PlatformWork(label: "test.kept-stop"))
            _ = try await workflow.open()
            workflow.admitStop([.dns], reason: .session)
            let owner = try XCTUnwrap(workflow.pendingDNSStop)
            files.arm(step)
            let writing = Task { await workflow.saveOwedDNSStop(for: owner) }
            let parked = await files.waitUntilParked()
            XCTAssertTrue(parked, "Park the same Stop on each side of its last replacement claim (#463).")
            XCTAssertTrue(workflow.keepDNSConfiguredAfterKeptStop(owner))
            files.release()
            let late = await writing.value
            XCTAssertEqual(late.save, .owed, "A stale disable cannot discharge an enable, even under the same Stop revision (#463).")
            XCTAssertEqual(files.replacements, step == .read ? 0 : 1)
            XCTAssertTrue(workflow.dnsIntent.configured)
            let retry = await workflow.saveOwedDNSStop(for: owner)
            XCTAssertEqual(retry.save, .saved)
            XCTAssertEqual(files.replacements, step == .read ? 0 : 2,
                           "An unclaimed disable leaves the enable in place. A claimed write needs one correction (#463).")
        }
    }

    /// Stop admitted while the commit is still queued behind a blocked physical job, so before its claim is checked. A queued commit has
    /// no I/O yet, so the revocation is observed at the claim, not at a file read. The claim is revoked before the write, so nothing is
    /// written, the runtime write is held behind the platform write, and the Start stops without applying anything.
    @RuntimeActor func testAStopAdmittedBeforeTheClaimRevokesTheWriteAndNothingApplies() async throws {
        let (session, directory) = try scratchSession()
        defer {
            releaseScratchStateRoot(session)
            try? FileManager.default.removeItem(at: directory)
        }
        let files = ParkingFiles()
        let queue = PlatformWork(label: "test.workflow-phase.queue")
        let workflow = workflow(session, files: files, work: queue)
        _ = try await workflow.open()
        let ticket = try workflow.admitStart().get()

        // A blocked job holds the queue. The commit queues behind it and waits there until the blocker is released. Each step is observed
        // rather than timed: the blocker has started, and the workflow is in flight, which means it passed its admission and awaits the commit.
        let blocked = DispatchSemaphore(value: 0)
        let started = LockedCount()
        let blocker = Task {
            await queue.run {
                started.set(1)
                blocked.wait()
            }
        }
        for _ in 0..<2_000 where started.value != 1 {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(started.value, 1, "the blocked job holds the queue")
        let prepared = Task { await workflow.prepareStart(ticket) }
        for _ in 0..<2_000 where workflow.isIdle {
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertFalse(workflow.isIdle, "the commit waits behind the blocked job")
        workflow.admitStop()
        blocked.signal()
        await blocker.value
        let outcome = await prepared.value

        XCTAssertEqual(files.replacements, 0, "a revoked claim writes nothing")
        XCTAssertEqual(outcome.preparation.isSuperseded, true)
        XCTAssertEqual(outcome.events, [
            .committed(ConfigurationWorkflowCommitted(file: .runtime, write: .notAttempted(.heldBehindPlatform))),
            .committed(ConfigurationWorkflowCommitted(file: .platform, write: .notAttempted(.superseded))),
            .superseded(ConfigurationWorkflowSuperseded(phase: .start, generation: 1, current: 2)),
        ])
    }

    /// Stop admitted while the platform replacement is in flight. The replacement finishes its read-back and reports it persisted. The
    /// runtime write's claim is then revoked, so the runtime file is not written, and nothing applies.
    @RuntimeActor func testAStopAdmittedDuringAStartedReplacementCompletesIt() async throws {
        let (session, directory) = try scratchSession()
        defer {
            releaseScratchStateRoot(session)
            try? FileManager.default.removeItem(at: directory)
        }
        let files = ParkingFiles()
        let workflow = workflow(session, files: files, work: PlatformWork(label: "test.workflow-phase"))
        _ = try await workflow.open()
        let ticket = try workflow.admitStart().get()

        files.arm(.replace)
        let prepared = Task { await workflow.prepareStart(ticket) }
        let parked = await files.waitUntilParked()
        XCTAssertTrue(parked, "the platform replacement was reached after its claim passed")
        workflow.admitStop()
        files.release()
        let outcome = await prepared.value

        XCTAssertEqual(files.replacements, 1, "only the started platform replacement wrote; the revoked runtime write did not")
        XCTAssertEqual(outcome.preparation.isSuperseded, true)
        XCTAssertEqual(outcome.events, [
            .committed(ConfigurationWorkflowCommitted(file: .runtime, write: .notAttempted(.superseded))),
            .committed(ConfigurationWorkflowCommitted(file: .platform, write: .persisted(reportedError: false))),
            .superseded(ConfigurationWorkflowSuperseded(phase: .start, generation: 1, current: 2)),
        ])
    }

    /// Advance the same clock the worker reads without allowing the Quit timer to run. The owner can be busy at the cutoff (#464).
    @RuntimeActor func testQuitChecksTheDeadlineAtAdmissionClaimAndSettlementBeforeItsTimerRuns() async throws {
        for step in [Step.read, .replace] {
            let (session, directory) = try scratchSession()
            defer {
                if releaseScratchStateRoot(session) == .released { removeScratch([directory]) }
            }
            let files = ParkingFiles()
            let clock = ManualRuntimeTiming()
            let store = ConfigurationStore(session: session, access: files, work: PlatformWork(label: "test.quit-claim"), timing: clock.timing)
            let workflow = RuntimeConfigurationWorkflow(store: store, incarnation: RuntimeServiceFixtures.incarnation(1), startupAllowsMissing: true)
            _ = try await workflow.open()
            let capture = workflow.editorCapture()
            guard case .absent(let baseline) = capture.components.preferences else { return XCTFail("Begin without a preferences sidecar") }
            var preferences = capture.values.preferences
            preferences.showMenuBarIcon.toggle()
            let candidate = preferences
            let save = RuntimeServiceFixtures.requestID(1)
            let other = RuntimeServiceFixtures.requestID(2)
            let parts = try ControlQuitFlush(configuration: other, preferences: save)
            workflow.admitStop(terminal: true)
            let window = RuntimeQuitFlush(until: clock.now.advanced(by: .seconds(1)), admitting: parts, workflow: workflow)
            XCTAssertTrue(window.admit(.preferences, requestID: save))
            let ticket = try workflow.admitSave(requestID: save, quitFlush: true).get()
            files.arm(step)
            let write = Task { await workflow.savePreferences(ticket, candidate, expecting: baseline) }
            let parked = await files.waitUntilParked()
            XCTAssertTrue(parked, "Park the missing sidecar's source read or its claimed write before advancing the Quit clock (#464).")
            XCTAssertTrue(window.reserves(other))
            clock.advance(by: .seconds(1))
            XCTAssertFalse(window.reserves(other), "A delayed timer cannot extend a Quit reservation (#464).")
            XCTAssertFalse(window.admit(.configuration, requestID: other))
            XCTAssertFalse(workflow.isIdle, "Quit must keep physical ownership until the worker returns (0015).")
            files.release()
            let outcome = await write.value
            window.finish(.preferences)
            if step == .read {
                XCTAssertEqual(outcome.write, .notAttempted(.superseded), "Recheck the deadline after the source read (#464).")
                XCTAssertEqual(files.replacements, 0)
            } else {
                XCTAssertEqual(outcome.write?.isVerified, true, "Keep the receipt of a write claimed before the deadline (0015).")
                XCTAssertEqual(files.replacements, 1)
            }
            XCTAssertTrue(workflow.isIdle)
            window.quitDidEnd()
            let settled = await window.settled()
            XCTAssertFalse(settled, "A late Quit completion cannot report success ahead of the timer (#464).")
        }
    }

    /// The poll can see a free slot after the cutoff either way. Only its actual release time distinguishes the two (#464, decision 0065).
    @RuntimeActor func testAStartUsesTheStoreReleaseTimeWhenItsPollRunsLate() async throws {
        for release in [Duration.milliseconds(4_999), .seconds(5), .milliseconds(5_001)] {
            let (session, directory) = try scratchSession()
            defer {
                if releaseScratchStateRoot(session) == .released { removeScratch([directory]) }
            }
            let files = ParkingFiles()
            let clock = ManualRuntimeTiming()
            let store = ConfigurationStore(session: session, access: files, work: PlatformWork(label: "test.start-cutoff"), timing: clock.timing)
            let workflow = RuntimeConfigurationWorkflow(
                store: store, incarnation: RuntimeServiceFixtures.incarnation(1), startupAllowsMissing: true, startStoreWait: .seconds(5)
            )
            _ = try await workflow.open()
            files.arm(.read)
            let reload = Task { await workflow.reload(capturedAt: workflow.generation) }
            let parked = await files.waitUntilParked()
            XCTAssertTrue(parked, "Hold the reload in its store slot for the Start wait (0065).")
            let ticket = try workflow.admitStart().get()
            let start = Task { await workflow.prepareStart(ticket) }
            let waiting = await awaitState { clock.armedTimerCount == 1 }
            XCTAssertTrue(waiting, "The saved Start must wait before the reload releases its slot (0065).")
            clock.advance(by: release)
            files.release()
            _ = await reload.value
            clock.advance(by: .milliseconds(5_010) - release)
            clock.fireAll()
            let outcome = await start.value
            XCTAssertEqual(outcome.waited, .milliseconds(5_010))
            if release < .seconds(5) {
                guard case .ready = outcome.preparation else { return XCTFail("An on-time release counts even on a late poll (0065).") }
                XCTAssertTrue(files.replacements > 0)
            } else {
                XCTAssertTrue(outcome.storeBusy, "A release at or after the cutoff cannot admit a Start (#464).")
                XCTAssertNil(outcome.commit)
                XCTAssertEqual(files.replacements, 0)
            }
            workflow.retire(ticket)
        }
    }

    /// Start admitted during a reload's read. The reload's observation is durable, but it names no applied input.
    @RuntimeActor func testAReloadStaleAtItsReadAppliesNothing() async throws {
        let (session, directory) = try scratchSession()
        defer {
            releaseScratchStateRoot(session)
            try? FileManager.default.removeItem(at: directory)
        }
        let files = ParkingFiles()
        let workflow = workflow(session, files: files, work: PlatformWork(label: "test.workflow-phase"))
        _ = try await workflow.open()

        let captured = workflow.generation
        files.arm(.read)
        let reload = Task { await workflow.reload(capturedAt: captured) }
        let parked = await files.waitUntilParked()
        XCTAssertTrue(parked, "the reload's read was reached")
        _ = try workflow.admitStart().get()
        files.release()
        let outcome = await reload.value

        XCTAssertNil(outcome.applied)
        XCTAssertFalse(outcome.adopted)
        XCTAssertEqual(outcome.events.last, .superseded(ConfigurationWorkflowSuperseded(phase: .reload, generation: 0, current: 1)))
        XCTAssertEqual(files.replacements, 0, "a reload writes nothing")
    }
}

private extension RuntimeConfigurationWorkflow.StartPreparation {
    var isSuperseded: Bool {
        if case .superseded = self { true } else { false }
    }
}
