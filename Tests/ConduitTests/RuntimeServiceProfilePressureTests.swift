// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ConduitControl
@testable import ConduitRuntime
import ConduitShared
import ProxyKernel

/// Capacity, Stop and status pressure under the candidate lanes, through the production transport and the manual owner hops. Every bound comes
/// from `RuntimeServiceProfileCandidate.limits()`. Each reply is decoded, and each outcome is counted in exactly one category: an admitted or
/// status reply of the expected kind, a host failure with its code (a wire failure or a rejected admission), a typed lane refusal, or an
/// unexpected outcome kept with its description. Every launched call and every parked pull is retained. Teardown cancels what has not ended,
/// pumps the owner in a bounded wait, and awaits only the tasks that have recorded their end. The counts are the evidence, and no timeout,
/// latency or memory figure is asserted.
final class RuntimeServiceProfilePressureTests: XCTestCase {
    /// Under the candidate lanes, Stop and status answers are the same with an ordinary flood alone and with the stream lane full of parked pulls.
    @RuntimeActor func testCandidateStopAndStatusAnswersAreTheSameWithAFullStreamLane() async throws {
        let limits = try RuntimeServiceProfileCandidate.limits()
        let flood = try await RuntimeServicePressure.measure(
            "RUNTIME-SERVICE-PROFILE pressure candidate-ordinary-flood", limits: limits, streamPressure: false, excessReads: 4
        )
        let streams = try await RuntimeServicePressure.measure(
            "RUNTIME-SERVICE-PROFILE pressure candidate-ordinary-flood+stream-lane-full", limits: limits, streamPressure: true, excessReads: 4
        )
        XCTAssertEqual(flood.stopAnswered, streams.stopAnswered, "Stop is independent of stream pressure")
        XCTAssertEqual(flood.statusAnswered, streams.statusAnswered, "status is independent of stream pressure")
    }

    /// The candidate's stream lane equals its subscriber limit, so the lane is full exactly when the table is full. Through the public framed client,
    /// a ninth subscription opens as a stream whose first frame is the host's typed refusal. The refusal is
    /// `RuntimeClientError.wire(.subscriberLimit)` at the first pull, and it changes nothing. The parked pulls are then torn down.
    @RuntimeActor func testCandidateNinthSubscriptionIsRefusedAsTheTypedSubscriberLimitAtItsFirstPull() async throws {
        let limits = try RuntimeServiceProfileCandidate.limits()
        try await RuntimeServicePressure.run(limits: limits, parking: limits.streamLaneCapacity) { fixture in
            let harness = fixture.harness
            let transport = fixture.transport
            XCTAssertEqual(harness.core.openSubscriberCount, limits.subscriberLimit)
            let clock = harness.timing
            let client = try makeFramedRuntimeClient(
                transport: transport,
                limits: fixture.replyLimits,
                wireBudgetCap: .seconds(60),
                now: { clock.now }
            )
            let deadline = fixture.deadline
            // The open is answered by the transport. The host's refusal is the stream's first frame, so it surfaces at the first pull.
            let subscription = try await runCall(harness.scheduling) {
                try await client.subscribe(.live, deadline: deadline)
            }
            do {
                _ = try await subscription.next(deadline)
                XCTFail("the ninth subscription must be refused at its first pull")
            } catch let error as RuntimeClientError {
                XCTAssertEqual(error, .wire(.subscriberLimit), "the refusal is the typed subscriber-limit failure")
            } catch {
                XCTFail("the refusal must be a RuntimeClientError, got \(error)")
            }
            XCTAssertEqual(harness.core.openSubscriberCount, limits.subscriberLimit, "a refused subscription changes nothing")
            XCTAssertEqual(transport.lanes.inFlight(.stream), limits.streamLaneCapacity)

            subscription.cancel()
        }
    }

    /// Each module's Stop lane holds the candidate's reservations. A Stop beyond them is refused as a typed lane-busy, with nothing sent, and the
    /// other modules' Stops are still admitted while that module's lane is held.
    @RuntimeActor func testCandidateStopLanePerModuleHoldsItsReservationsWhileOtherModulesStayAdmitted() async throws {
        let limits = try RuntimeServiceProfileCandidate.limits()
        try await RuntimeServicePressure.run(limits: limits) { fixture in
            let stopLane = limits.stopLaneCapacityPerScope
            let attempts = stopLane + 1
            let dns = RuntimeServicePressure.Tally()
            for n in 0..<attempts {
                try fixture.launch(900 + n, .submit(RuntimeServiceFixtures.request(900 + n, .stop(.dns))), tally: dns)
            }
            let reserved = await awaitState {
                fixture.transport.lanes.inFlight(.stop(.module(.dns))) == stopLane && dns.laneBusy == attempts - stopLane
            }
            XCTAssertTrue(reserved, "the dns Stop lane holds exactly its own reservations, and refuses the one beyond them")

            let others = RuntimeServicePressure.Tally()
            for (index, module) in [ControlModule.proxy, .tunnels].enumerated() {
                try fixture.launch(950 + index, .submit(RuntimeServiceFixtures.request(950 + index, .stop(module))), tally: others)
            }
            let othersReserved = await awaitState {
                fixture.transport.lanes.inFlight(.stop(.module(.proxy))) == 1 && fixture.transport.lanes.inFlight(.stop(.module(.tunnels))) == 1
            }
            XCTAssertTrue(othersReserved, "the other modules' Stops are admitted while dns holds its lane")
            try await fixture.drain(rounds: stopLane + 2, stage: "stop-lane")
            let resolved = await awaitState { dns.resolved == attempts && others.resolved == 2 }
            XCTAssertTrue(resolved, "every Stop resolves once the owner drains")
            dns.check("DNS Stops", answered: stopLane, busy: attempts - stopLane)
            others.check("Other modules' Stops", answered: 2, busy: 0)
            print(
                "RUNTIME-SERVICE-PROFILE stop-lane dns attempts=\(attempts) stopLanePerModule=\(stopLane)"
                    + " admitted=\(dns.answered) laneBusy=\(dns.laneBusy) hostFailures=\(dns.hostFailures.count)"
                    + " otherModulesAdmitted=\(others.answered)"
            )
        }
    }

    /// The event ring and the ingress hold the candidate's bounds. A flood beyond the ingress queue is one loss marker, and the held snapshot stays
    /// one generation at a time within its byte bound. A Stop is admitted during the flood. The flood sizes are derived from the candidate's ring
    /// and ingress, so no count is a free literal.
    @RuntimeActor func testCandidateEventAndSnapshotFloodKeepsTheWindowBoundedAndAdmitsAStop() async throws {
        let limits = try RuntimeServiceProfileCandidate.limits()
        let harness = try RuntimeServiceHarness(limits: limits)
        defer { harness.finishOwnerHops() }
        // Positions past the ring, so the window must slide. The overflow is a fixture choice of 88 positions.
        let drained = limits.ringCapacity + 88
        for _ in 0..<drained {
            harness.core.ingest(ControlRuntimeEvent(timestamp: Date(timeIntervalSince1970: 1), kind: "proxy", event: "test.event"))
            harness.scheduling.drainAll()
        }
        XCTAssertEqual(harness.core.observedHighWater, drained)
        XCTAssertEqual(harness.core.observedFirstRetained, drained - limits.ringCapacity + 1, "the ring keeps its newest positions")

        // An undrained flood beyond the ingress queue.
        let undrained = limits.ingressCapacity + 36
        for _ in 0..<undrained {
            harness.core.ingest(ControlRuntimeEvent(timestamp: Date(timeIntervalSince1970: 2), kind: "proxy", event: "test.event"))
        }
        harness.scheduling.drainAll()
        XCTAssertEqual(
            harness.core.observedHighWater,
            drained + limits.ingressCapacity + 1,
            "a flood beyond the ingress queue is one loss marker"
        )

        let changes = 40
        for revision in 0..<changes {
            harness.owner.snapshotValue = try observationSnapshot(presentation: 10 + revision)
            harness.core.ownerDidChange()
        }
        XCTAssertEqual(harness.core.snapshotGeneration, changes, "each real change is one generation")
        XCTAssertLessThanOrEqual(harness.core.retainedSnapshotBytes, limits.latestSnapshotByteCapacity)

        let stop = harness.core.submit(try RuntimeServiceFixtures.request(700, .stop(.dns)))
        guard case .accepted = stop else {
            return XCTFail("a Stop is admitted under the candidate event and snapshot flood, got \(stop)")
        }
        print(
            "RUNTIME-SERVICE-PROFILE pressure-state highWater=\(harness.core.observedHighWater)"
                + " firstRetained=\(harness.core.observedFirstRetained) snapshotGeneration=\(harness.core.snapshotGeneration)"
                + " retainedSnapshotBytes=\(harness.core.retainedSnapshotBytes) latestSnapshotByteCapacity=\(limits.latestSnapshotByteCapacity)"
                + " outcomes=\(harness.core.outcomeCount) aliasBytes=\(harness.core.aliasBytesTotal)"
                + " retainedByteBudget=\(limits.retainedByteBudget)"
        )
    }
}
