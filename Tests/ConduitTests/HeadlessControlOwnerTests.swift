// SPDX-License-Identifier: Apache-2.0
@testable import ConduitControl
import ConduitShared
import Foundation
import ProxyKernel
import XCTest

/// What `pm-proxy` admits and when it ends (decision 0078). The same owner behind its real socket is `pm-sim headless-control`.
final class HeadlessControlOwnerTests: XCTestCase {
    @RuntimeActor
    func testTheProcessEndsOnlyWithItsLastModule() async throws {
        let fixture = Fixture()
        try await fixture.orchestrator.startProxy()
        await fixture.orchestrator.startDNS()

        let proxyStopped = await fixture.run(.stop(.proxy))
        XCTAssertNotNil(proxyStopped)
        XCTAssertEqual(fixture.orchestrator.snapshot.dnsRunState, .running, "a Stop stops only the module it names")
        XCTAssertEqual(fixture.ends, 0)

        let dnsStopped = await fixture.run(.stop(.dns))
        XCTAssertNotNil(dnsStopped)
        XCTAssertEqual(fixture.ends, 1)
    }

    @RuntimeActor
    func testCommandsForTheMachineAreRefused() async throws {
        let fixture = Fixture()
        let zero = try XCTUnwrap(ControlLifecycleRevision(rawValue: 0))
        for command: ControlRuntimeCommand in [
            .start(.proxy, ifModuleRevision: zero), .restart(.proxy, ifLifecycleRevision: zero), .testDNS,
            .refreshPreflight(helperReplaced: false), .credentialsChanged, .checkSystemDNSRelease,
        ] {
            XCTAssertEqual(fixture.fence(command), .rejected(.notImplemented), "\(command.kind.rawValue)")
        }
    }

    @RuntimeActor
    func testAnUpstreamTestRunsOnlyAgainstTheSettingsItWasChosenFrom() async throws {
        let fixture = Fixture()
        let known = ControlUpstreamID(rawValue: fixture.upstream.id)
        let first = try XCTUnwrap(ControlConfigRevision(rawValue: 0))
        XCTAssertEqual(
            fixture.fence(.testUpstream(ControlUpstreamReference(configRevision: first, upstreamID: ControlUpstreamID(rawValue: UUID())))),
            .rejected(.unknownUpstream)
        )
        try await fixture.owner.reload()
        XCTAssertEqual(
            fixture.fence(.testUpstream(ControlUpstreamReference(configRevision: first, upstreamID: known))), .rejected(.staleRevision),
            "the name may mean another upstream after a reload"
        )
    }

    @RuntimeActor
    func testOnlyAReloadThatAppliedIsANewRevision() async throws {
        let fixture = Fixture()
        fixture.reloadFailure = ProxyConfigError.invalid
        let refused = await fixture.run(.reload)
        XCTAssertEqual(Self.result(refused), .reload(.refused(.invalidContent)))
        XCTAssertEqual(fixture.owner.snapshot()?.stamp.configRevision.rawValue, 0)

        fixture.reloadFailure = nil
        let applied = await fixture.run(.reload)
        XCTAssertEqual(Self.result(applied), .reload(.adopted(.reconcileAttempted(currentAtEnd: true))))
        XCTAssertEqual(fixture.owner.snapshot()?.stamp.configRevision.rawValue, 1)
    }

    /// A reload publishes its settings first and then waits for their effects. A client that reads or tests during that wait must meet
    /// one configuration, not the new settings under the old revision (#588).
    @RuntimeActor
    func testNewSettingsNeverShowUnderTheOldRevision() async throws {
        let fixture = Fixture()
        let first = try XCTUnwrap(ControlConfigRevision(rawValue: 0))
        let test = ControlRuntimeCommand.testUpstream(
            ControlUpstreamReference(configRevision: first, upstreamID: ControlUpstreamID(rawValue: fixture.upstream.id))
        )
        fixture.next.profileName = "After"
        fixture.next.upstreams[0].port = 10
        // A stopped proxy publishes nothing for the upstream. The sign-in change makes the reload publish a snapshot.
        fixture.next.auth.username = "another"
        var duringReload: [(profile: String?, revision: Int?, test: ControlOwnerFenceResult)] = []
        fixture.orchestrator.onSnapshotChange = { [fixture] _ in
            let seen = fixture.owner.snapshot()
            duringReload.append((seen?.profileName, seen?.stamp.configRevision.rawValue, fixture.fence(test)))
        }
        // Attaching the observer delivers the state before the reload.
        duringReload.removeAll()
        let current = try await fixture.owner.reload()
        fixture.orchestrator.onSnapshotChange = nil
        XCTAssertTrue(current)

        XCTAssertFalse(duringReload.isEmpty, "the changed sign-in must publish a snapshot while the reload applies")
        for seen in duringReload {
            XCTAssertEqual(seen.profile, "After")
            XCTAssertEqual(seen.revision, 1)
            XCTAssertEqual(seen.test, .rejected(.staleRevision))
        }
    }

    @RuntimeActor
    func testAReloadThatAStopOvertookIsNotCurrent() async throws {
        let fixture = Fixture()
        fixture.next.auth.username = "another"
        var stops: [ControlOwnerFenceResult] = []
        fixture.orchestrator.onSnapshotChange = { [fixture] _ in
            if fixture.owner.snapshot()?.stamp.configRevision.rawValue == 1, stops.isEmpty { stops.append(fixture.fence(.stop(.dns))) }
        }
        let overtaken = await fixture.run(.reload)
        fixture.orchestrator.onSnapshotChange = nil
        XCTAssertEqual(stops, [.admitted])
        XCTAssertEqual(Self.result(overtaken), .reload(.adopted(.reconcileAttempted(currentAtEnd: false))))
    }

    @RuntimeActor
    func testNothingIsAdmittedOnceTheProcessEnds() async {
        let fixture = Fixture()
        XCTAssertTrue(fixture.owner.beginEnding())
        XCTAssertFalse(fixture.owner.beginEnding(), "a signal during a Stop must not tear down twice")
        XCTAssertEqual(fixture.fence(.stop(.proxy)), .rejected(.hostStopping))
        XCTAssertEqual(fixture.fence(.reload), .rejected(.hostStopping))
    }

    private static func result(_ outcome: ControlOperationOutcome?) -> ControlCommandResult? {
        guard case .completed(let completion)? = outcome else { return nil }
        return completion.result
    }

    private enum ProxyConfigError: Error { case invalid }

    @RuntimeActor
    private final class Fixture {
        let upstream = UpstreamProxy(name: "Spare", host: "127.0.0.1", port: 9, enabled: false, priority: 0)
        let orchestrator: ProxyOrchestrator
        private(set) var owner: HeadlessControlOwner!
        var reloadFailure: (any Error)?
        /// What the next reload reads.
        var next: ProxyConfig
        private(set) var ends = 0

        init() {
            var config = GenericDefaults.shared.makeConfig()
            config.localPort = 0
            config.dnsForwarderPort = 0
            config.upstreams = [upstream]
            next = config
            orchestrator = ProxyOrchestrator(config: config, logger: DiscardingLogSink())
            owner = HeadlessControlOwner(orchestrator: orchestrator) { [weak self] in
                guard let self else { throw CancellationError() }
                if let failure = reloadFailure { throw failure }
                return next
            } end: { [weak self] in
                self?.ends += 1
            }
        }

        func fence(_ command: ControlRuntimeCommand, operation: ControlOperationID = ControlOperationID(rawValue: UUID())) -> ControlOwnerFenceResult {
            owner.fence(command, request: ControlRequestID(rawValue: UUID()), operation: operation, candidate: nil)
        }

        /// Admits and runs one command until nothing of it is left. Nil when it was not admitted.
        func run(_ command: ControlRuntimeCommand) async -> ControlOperationOutcome? {
            let operation = ControlOperationID(rawValue: UUID())
            guard fence(command, operation: operation) == .admitted else { return nil }
            var settled: ControlOperationOutcome?
            await withCheckedContinuation { continuation in
                owner.startEffect(command, operation: operation, report: ControlEffectReport(
                    settled: { settled = $0 }, quiesced: { continuation.resume() }
                ))
            }
            return settled
        }
    }
}
