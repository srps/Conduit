// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ConduitControl
@testable import ConduitRuntime
import ConduitShared
import ProxyKernel

/// The small fixture and the candidate profile drive the same stalled owner. Keep every task and stream until the
/// last observation, including partial setup when encoding, opening a stream or the test itself throws (#499).
@RuntimeActor
final class RuntimeServicePressure {
    @RuntimeActor
    final class Tally {
        var answered = 0
        var laneBusy = 0
        var hostFailures: [String] = []
        var unexpected: [String] = []
        var resolved: Int { answered + laneBusy + hostFailures.count + unexpected.count }

        func record(_ message: ControlRuntimeMessage, for call: ControlRuntimeCall, id: ControlRequestID) {
            guard message.correlation == id, case .response(let response) = message.body else {
                unexpected.append("expected a response echoing \(id)")
                return
            }
            switch (call, response) {
            case (.submit, .admission(.accepted)), (.submit, .admission(.joined)), (.readSnapshot, .snapshot):
                answered += 1
            case (_, .admission(.rejected(let code))):
                hostFailures.append("rejected \(code)")
            case (_, .failure(let code)):
                hostFailures.append("failure \(code)")
            default:
                unexpected.append("reply \(response.kind) for \(call.kind)")
            }
        }

        func check(_ label: String, answered expected: Int, busy: Int) {
            XCTAssertEqual(hostFailures, [], "\(label) must succeed at the host. A refusal is not an answer (#511).")
            XCTAssertEqual(unexpected, [], "\(label) must decode the matching response or a typed lane refusal (#511).")
            XCTAssertEqual(answered, expected, "\(label) should admit its available capacity under pressure")
            XCTAssertEqual(laneBusy, busy, "\(label) should refuse only calls beyond the lane capacity")
        }
    }

    private struct Pending {
        let task: Task<Void, Never>
        let ended: @RuntimeActor () -> Bool
    }

    let harness: RuntimeServiceHarness
    let transport: RuntimeInMemoryTransport
    let deadline: RuntimeDeadline
    let replyLimits: ControlFrameLimits
    private let requestLimits: ControlFrameLimits
    private var streams: [ControlRuntimeStream] = []
    private var tasks: [Pending] = []

    private init(_ limits: RuntimeServiceLimits) throws {
        harness = try RuntimeServiceHarness(limits: limits)
        transport = harness.transport()
        deadline = RuntimeDeadline.after(.seconds(60), from: harness.timing.now)
        requestLimits = try ControlFrameLimits(maxFrameBytes: limits.maxRequestBytes)
        replyLimits = try ControlFrameLimits(maxFrameBytes: limits.maxReplyBytes)
    }

    static func run<T>(
        limits: RuntimeServiceLimits,
        parking count: Int = 0,
        _ body: @RuntimeActor (RuntimeServicePressure) async throws -> T
    ) async throws -> T {
        let fixture = try RuntimeServicePressure(limits)
        let result: T
        do {
            try await fixture.parkPulls(count)
            result = try await body(fixture)
        } catch {
            await fixture.finish()
            throw error
        }
        await fixture.finish()
        return result
    }

    private func encoded(_ id: ControlRequestID, _ call: ControlRuntimeCall) throws -> Data {
        try ControlRuntimeCodec.encodeFrame(
            ControlRuntimeMessage(
                correlation: id,
                body: .request(ControlRuntimeRequest(budget: try RuntimeServiceFixtures.budget(), call: call))
            ),
            limits: requestLimits
        )
    }

    private func start(_ body: @escaping @RuntimeActor () async -> Void) {
        var ended = false
        let task = Task {
            await body()
            ended = true
        }
        tasks.append(Pending(task: task, ended: { ended }))
    }

    func launch(_ n: Int, _ call: ControlRuntimeCall, tally: Tally) throws {
        let id = RuntimeServiceFixtures.requestID(n)
        let request = try encoded(id, call)
        start { [transport, replyLimits, deadline] in
            do {
                let reply = try await transport.exchange(request, limits: replyLimits, deadline: deadline)
                tally.record(try ControlRuntimeCodec.decodeFullFrame(reply, limits: replyLimits), for: call, id: id)
            } catch ControlRuntimeTransportFailure.notSent(.transportBusy) {
                tally.laneBusy += 1
            } catch {
                tally.unexpected.append("\(error)")
            }
        }
    }

    /// The caller can inspect the extra subscription after a busy pull. The fixture still owns its cancellation.
    @discardableResult
    func openStream(_ n: Int) async throws -> ControlRuntimeStream {
        let id = RuntimeServiceFixtures.requestID(n)
        let frame = try encoded(id, .subscribe(.live))
        let stream = try await runCall(harness.scheduling) { [transport, replyLimits, deadline] in
            try await transport.openStream(frame, limits: replyLimits, deadline: deadline)
        }
        streams.append(stream)
        let first = try await stream.next(deadline)
        let message = try ControlRuntimeCodec.decodeFullFrame(first, limits: replyLimits)
        guard message.correlation == id, case .frame(.baseline) = message.body else {
            throw RuntimeWaitEnd.invalidReply
        }
        return stream
    }

    private func parkPulls(_ count: Int) async throws {
        guard count > 0 else { return }
        // Open every stream before the first pull, so no open waits behind a parked pull.
        for n in 0..<count {
            try await openStream(600 + n)
        }
        for stream in streams {
            start { [deadline] in
                do {
                    _ = try await stream.next(deadline)
                    XCTFail("A parked pull delivered a frame before teardown. Check the baseline and the stalled owner (#499).")
                } catch {
                    XCTAssertTrue(
                        error as? RuntimeWaitEnd == .cancelled || error is CancellationError,
                        "The parked pull should end by cancellation, got \(error) (#499)."
                    )
                }
            }
        }
        try await drain(rounds: count, stage: "parking stream pulls")
        let held = await awaitState {
            harness.core.parkedWaiterCount == count && transport.lanes.inFlight(.stream) == count
        }
        guard held else {
            XCTFail("Expected \(count) parked waits and stream reservations before applying pressure (#499).")
            throw RuntimeWaitEnd.invalidReply
        }
    }

    /// A lane can be reserved before its first round is queued. Draining on a refusal count alone can miss that round (#381).
    func drain(rounds: Int, stage: String) async throws {
        let ready = await awaitState { harness.scheduling.pendingCount == rounds }
        guard ready else {
            XCTFail("\(stage) queued \(harness.scheduling.pendingCount) rounds. Wait for all \(rounds) admitted calls before draining (#381).")
            throw ManualDriveExhausted(hops: harness.scheduling.pendingCount)
        }
        harness.scheduling.drainAll()
    }

    private func finish() async {
        for pending in tasks where !pending.ended() { pending.task.cancel() }
        for stream in streams { stream.cancel() }
        let ended = await awaitState {
            harness.scheduling.drainAll()
            return tasks.allSatisfy { $0.ended() }
        }
        XCTAssertTrue(ended, "A pressure task never ended. Cancel pulls and pump owner releases before joining tasks (#499).")
        // Awaiting an unfinished task would block the only driver of the manual scheduler.
        for pending in tasks where pending.ended() { await pending.task.value }
        for operation in harness.owner.startedOperations { harness.owner.quiesce(operation) }
        let released = await awaitState {
            harness.scheduling.drainAll()
            return transport.lanes.inFlight(.ordinary) == 0
                && transport.lanes.inFlight(.read) == 0
                && transport.lanes.inFlight(.stream) == 0
                && ControlModule.allCases.allSatisfy { transport.lanes.inFlight(.stop(.module($0))) == 0 }
                && harness.timing.armedTimerCount == 0 && harness.timing.heldCancellationCount == 0
                && harness.owner.liveEffectCount == 0 && harness.core.liveOperationCount == 0
        }
        XCTAssertTrue(released, "A lane, timer or effect outlived the pressure test. Check cancellation and quiescence (#499).")
        harness.finishOwnerHops()
    }

    /// The ordinary flood, one Stop per module and snapshot reads compete while the same owner is stalled.
    static func measure(
        _ label: String, limits: RuntimeServiceLimits, streamPressure: Bool, excessReads: Int
    ) async throws -> (stopAnswered: Int, statusAnswered: Int) {
        let held = streamPressure ? limits.streamLaneCapacity : 0
        return try await run(limits: limits, parking: held) { fixture in
            let ordinaryAttempts = limits.ordinaryLaneCapacity + 4
            let ordinary = Tally()
            for n in 0..<ordinaryAttempts {
                try fixture.launch(300 + n, .submit(RuntimeServiceFixtures.request(300 + n, .testDNS)), tally: ordinary)
            }
            let full = await awaitState { ordinary.laneBusy == ordinaryAttempts - limits.ordinaryLaneCapacity }
            XCTAssertTrue(full, "Fill the ordinary lane before issuing Stops under pressure (#511).")

            let modules = ControlModule.allCases
            let stops = Tally()
            for (index, module) in modules.enumerated() {
                try fixture.launch(400 + index, .submit(RuntimeServiceFixtures.request(400 + index, .stop(module))), tally: stops)
            }
            let reserved = await awaitState { modules.allSatisfy { fixture.transport.lanes.inFlight(.stop(.module($0))) == 1 } }
            XCTAssertTrue(reserved, "Each Stop needs its own lane while the ordinary lane is full (#511).")

            let statusAttempts = limits.readLaneCapacity + excessReads
            let status = Tally()
            for n in 0..<statusAttempts {
                try fixture.launch(500 + n, .readSnapshot, tally: status)
            }
            let busy = await awaitState { status.laneBusy == excessReads }
            XCTAssertTrue(busy, "Wait for the excess reads to reach the full lane before draining (#511).")
            try await fixture.drain(rounds: limits.ordinaryLaneCapacity + modules.count + limits.readLaneCapacity, stage: label)
            let resolved = await awaitState {
                ordinary.resolved == ordinaryAttempts && stops.resolved == modules.count && status.resolved == statusAttempts
            }
            XCTAssertTrue(resolved, "Once the owner drains, all pressure calls must resolve before measuring (#381).")
            ordinary.check("Ordinary calls", answered: limits.ordinaryLaneCapacity, busy: ordinaryAttempts - limits.ordinaryLaneCapacity)
            stops.check("Stop", answered: modules.count, busy: 0)
            status.check("Status", answered: limits.readLaneCapacity, busy: excessReads)
            print(
                "\(label): streams held=\(held)"
                    + " | ordinary attempted=\(ordinaryAttempts) answered=\(ordinary.answered) laneBusy=\(ordinary.laneBusy)"
                    + " | stop modules answered=\(stops.answered)/\(modules.count)"
                    + " | status attempted=\(statusAttempts) answered=\(status.answered) laneBusy=\(status.laneBusy)"
                    + " | hostFailures=\(ordinary.hostFailures.count + stops.hostFailures.count + status.hostFailures.count)"
                    + " unexpected=\(ordinary.unexpected.count + stops.unexpected.count + status.unexpected.count)"
            )
            return (stops.answered, status.answered)
        }
    }
}
