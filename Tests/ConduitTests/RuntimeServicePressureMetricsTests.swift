// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ConduitControl
@testable import ConduitRuntime
import ConduitShared
import ProxyKernel

/// Stop and status admission under fake-owner pressure, through the production transport. The owner is stalled: its hops are queued and
/// not run until the test drains them. Parked stream pulls are real subscriptions, so each one holds a stream-lane reservation for as long
/// as its wait is parked. The counts come from the answers and the lane reservations, and they are printed as metrics. The assertions are the
/// invariants only: a Stop is admitted under the ordinary flood and under full stream pressure, a status read is answered from its own lane,
/// and a pull beyond the stream lane is refused as busy without ending its stream. No latency threshold is asserted, and nothing here is a
/// resource or RSS claim.
final class RuntimeServicePressureMetricsTests: XCTestCase {
    /// Stop admission and status answers with an ordinary flood alone, and with the stream lane full of parked pulls. Full stream pressure
    /// does not change either answer, so the stream lane is independent of the read lane, the ordinary lane and each module's stop.
    @RuntimeActor func testStopAndStatusAnswersAreTheSameWithAFullStreamLane() async throws {
        let limits = try RuntimeServiceFixtures.limits(subscribers: 3)
        let flood = try await RuntimeServicePressure.measure("PRESSURE ordinary-flood", limits: limits, streamPressure: false, excessReads: 2)
        let streams = try await RuntimeServicePressure.measure(
            "PRESSURE ordinary-flood+stream-lane-full", limits: limits, streamPressure: true, excessReads: 2
        )
        XCTAssertEqual(flood.stopAnswered, streams.stopAnswered, "Stop is independent of stream pressure")
        XCTAssertEqual(flood.statusAnswered, streams.statusAnswered, "status is independent of stream pressure")
    }

    /// A pull beyond the stream lane is refused as `transportBusy`, which consumes nothing and ends no stream. The other subscriptions keep
    /// their parked pulls, and the refused subscription stays open.
    @RuntimeActor func testAPullBeyondTheStreamLaneIsBusyAndNonTerminal() async throws {
        let limits = try RuntimeServiceFixtures.limits(subscribers: 3)
        try await RuntimeServicePressure.run(limits: limits, parking: limits.streamLaneCapacity) { fixture in
            let extra = try await fixture.openStream(700)
            guard fixture.transport.lanes.inFlight(.stream) == limits.streamLaneCapacity else {
                return XCTFail("the stream lane is full of parked pulls before the extra pull")
            }
            do {
                _ = try await extra.next(fixture.deadline)
                XCTFail("a pull beyond the stream lane must be refused")
            } catch {
                XCTAssertEqual(error as? RuntimeWaitEnd, .transportBusy)
            }
            XCTAssertEqual(fixture.harness.core.openSubscriberCount, 3, "a busy pull ends no subscription")
            XCTAssertEqual(fixture.transport.lanes.inFlight(.stream), limits.streamLaneCapacity)
        }
    }

    @RuntimeActor func testRejectedStopAndInvalidSnapshotAreHostFailures() async throws {
        try await RuntimeServicePressure.run(limits: RuntimeServiceFixtures.limits()) { fixture in
            fixture.harness.owner.answer = { _, _ in .rejected(.hostStopping) }
            fixture.harness.owner.snapshotValue = try RuntimeServiceFixtures.snapshot(incarnation: 2)
            let calls = RuntimeServicePressure.Tally()
            try fixture.launch(1, .submit(RuntimeServiceFixtures.request(1, .stop(.dns))), tally: calls)
            try fixture.launch(2, .readSnapshot, tally: calls)
            try await fixture.drain(rounds: 2, stage: "host refusals")
            let resolved = await awaitState { calls.resolved == 2 }
            XCTAssertTrue(resolved, "Both calls must reach the refusing host before checking the pressure metric (#511).")
            XCTAssertEqual(calls.hostFailures.count, 2, "Count both the rejected admission and wire failure separately from busy lanes (#511).")
            XCTAssertEqual(calls.answered, 0, "A decoded refusal must never inflate the pressure success count (#511).")
            XCTAssertTrue(fixture.harness.owner.startedOperations.isEmpty, "A refused Stop cannot launch an effect (#511).")
        }
    }

    @RuntimeActor func testThrowingAfterParkingAndLaunchingReleasesTheFixture() async throws {
        enum Exit: Error { case afterLaunch }
        weak var core: RuntimeServiceCore?
        do {
            try await RuntimeServicePressure.run(limits: RuntimeServiceFixtures.limits(), parking: 2) { fixture in
                core = fixture.harness.core
                try fixture.launch(1, .readSnapshot, tally: RuntimeServicePressure.Tally())
                throw Exit.afterLaunch
            }
        } catch Exit.afterLaunch {
            XCTAssertNil(core, "A thrown setup must join its tasks and drain subscriber releases before leaving the fixture (#499).")
        }
    }

    /// The retained window and the held snapshot stay bounded under an event flood and a snapshot flood, and a Stop is admitted during both.
    /// The ingress holds its own bound, so a flood with no drain becomes one loss marker, and the window moves only by its ring bound.
    @RuntimeActor func testAnEventAndSnapshotFloodKeepsTheRetainedStateBoundedAndAStopAdmitted() async throws {
        let harness = try RuntimeServiceHarness()
        defer { harness.finishOwnerHops() }
        for _ in 0..<40 {
            harness.core.ingest(ControlRuntimeEvent(timestamp: Date(timeIntervalSince1970: 1), kind: "proxy", event: "test.event"))
            harness.scheduling.drainAll()
        }
        XCTAssertEqual(harness.core.observedHighWater, 40)
        XCTAssertEqual(harness.core.observedFirstRetained, 40 - harness.limits.ringCapacity + 1, "the ring keeps its newest positions")

        for _ in 0..<20 {
            harness.core.ingest(ControlRuntimeEvent(timestamp: Date(timeIntervalSince1970: 2), kind: "proxy", event: "test.event"))
        }
        harness.scheduling.drainAll()
        XCTAssertEqual(harness.core.observedHighWater, 40 + harness.limits.ingressCapacity + 1, "a flood beyond the ingress queue is one loss marker")

        for revision in 10..<50 {
            harness.owner.snapshotValue = try observationSnapshot(presentation: revision)
            harness.core.ownerDidChange()
        }
        XCTAssertEqual(harness.core.snapshotGeneration, 40, "each real change is one generation, and the held snapshot is one")
        XCTAssertLessThanOrEqual(harness.core.retainedSnapshotBytes, harness.limits.latestSnapshotByteCapacity)

        let stop = harness.core.submit(try RuntimeServiceFixtures.request(700, .stop(.dns)))
        guard case .accepted = stop else {
            return XCTFail("a Stop is admitted under the event and snapshot flood, got \(stop)")
        }
        print(
            "PRESSURE-STATE highWater=\(harness.core.observedHighWater) firstRetained=\(harness.core.observedFirstRetained)"
                + " snapshotGeneration=\(harness.core.snapshotGeneration) retainedSnapshotBytes=\(harness.core.retainedSnapshotBytes)"
                + " outcomes=\(harness.core.outcomeCount) aliasBytes=\(harness.core.aliasBytesTotal)"
                + " retainedByteBudget=\(harness.limits.retainedByteBudget)"
        )
    }
}
