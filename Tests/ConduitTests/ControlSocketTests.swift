// SPDX-License-Identifier: Apache-2.0
@testable import ConduitControl
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import ProxyKernel
import XCTest

/// The control socket with a scripted service behind it (decision 0078): what a client may claim after each way an exchange can end. The
/// whole path over the actual service is `pm-sim control-socket`.
final class ControlSocketTests: XCTestCase {
    private var directory: URL!
    private var path: String { ControlSocket.path(in: directory) }

    override func setUpWithError() throws {
        // A socket path holds 103 bytes, so the usual temporary directory is too deep.
        directory = URL(fileURLWithPath: "/tmp/pm-sock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testAServiceWithNoFreePlaceIsReportedAsBusy() async throws {
        try await serving(Script(exchange: { _ in throw ControlRuntimeTransportFailure.notSent(.transportBusy) })) { client, _ in
            let failure = await Self.failure { try await Self.stop(client) }
            XCTAssertEqual(failure, .wire(.busy), "nothing was admitted, and the client must be told so")
        }
    }

    func testAStopWithNoAnswerIsNeverReportedAsRefused() async throws {
        let request = ControlRequestID(rawValue: UUID())
        try await serving(Script(exchange: { _ in throw ControlRuntimeTransportFailure.sent(.disconnected) })) { client, _ in
            let failure = await Self.failure { try await Self.stop(client, request: request) }
            XCTAssertEqual(failure, .admissionUnknown(request, .disconnected), "the Stop may have been admitted, so the client must look it up")
        }
    }

    func testAnotherVersionsAnswerNamesTheVersion() async throws {
        let answer = Data("{\"protocolVersion\":1,\"ok\":false}\n".utf8)
        try await serving(Script(exchange: { _ in answer })) { client, _ in
            let failure = await Self.failure { try await Self.stop(client) }
            XCTAssertEqual(failure, .wire(.unsupportedVersion))
        }
    }

    func testACorruptAnswerToAStopIsNeverReportedAsRefused() async throws {
        let corrupt = ["{}", #"{"version":"2"}"#, #"{"version":null}"#, "[]", "hello"]
        for answer in corrupt {
            let request = ControlRequestID(rawValue: UUID())
            try await serving(Script(exchange: { _ in Data("\(answer)\n".utf8) })) { client, _ in
                let failure = await Self.failure { try await Self.stop(client, request: request) }
                XCTAssertEqual(failure, .admissionUnknown(request, .invalidReply), "\(answer) states no version, so the Stop may have been admitted")
            }
        }
    }

    func testOnlyAnUnreadableRequestMayBeRefusedWithoutItsName() async throws {
        for code in ControlRuntimeErrorCode.allCases {
            let request = ControlRequestID(rawValue: UUID())
            let unnamed = ControlRuntimeMessage(correlation: .unreadable, body: .response(.failure(code)))
            let answer = try ControlRuntimeCodec.encodeFrame(unnamed, limits: try Self.frameLimits())
            let unreadable: Set<ControlRuntimeErrorCode> = [
                .frameTooLarge, .frameIncomplete, .unsupportedVersion, .unknownCommand, .malformedMessage, .invalidValue
            ]
            try await serving(Script(exchange: { _ in answer })) { client, _ in
                let failure = await Self.failure { try await Self.stop(client, request: request) }
                XCTAssertEqual(failure, unreadable.contains(code) ? .wire(code) : .admissionUnknown(request, .invalidReply), "\(code)")
            }
        }
    }

    func testAStopOfTheServerStillAnswersTheRequestItIsRunning() async throws {
        let running = expectation(description: "the service has the request")
        let gate = Gate()
        defer { gate.open() }
        let socket = path
        let operation = ControlOperationID(rawValue: UUID())
        let script = Script(exchange: { request in
            running.fulfill()
            await gate.wait()
            return try Self.reply(to: request, .admission(.accepted(operation)))
        })
        try await serving(script) { client, server in
            async let admission = Self.stop(client)
            await self.fulfillment(of: [running], timeout: 10)
            async let stopped: Void = server.stop()
            // The socket is gone before the running request ends.
            try await Self.eventually { !FileManager.default.fileExists(atPath: socket) }
            gate.open()
            let answered = try await admission
            XCTAssertEqual(answered, .accepted(operation))
            await stopped
        }
    }

    func testAServerStopDoesNotWaitForeverForAStuckRequest() async throws {
        let running = expectation(description: "the service has the request")
        let script = Script(exchange: { _ in
            running.fulfill()
            try await Task.sleep(for: .seconds(60))
            throw ControlRuntimeTransportFailure.sent(.deadlineExpired)
        })
        try await serving(script) { client, server in
            let request = ControlRequestID(rawValue: UUID())
            async let failure = Self.failure { try await Self.stop(client, request: request) }
            await self.fulfillment(of: [running], timeout: 10)
            let began = ContinuousClock.now
            await server.stop()
            XCTAssertLessThan(began.duration(to: .now), .seconds(10))
            let ended = await failure
            XCTAssertEqual(ended, .admissionUnknown(request, .disconnected))
        }
    }

    func testASubscriberThatStopsReadingIsDropped() async throws {
        let cancelled = expectation(description: "the service's stream is released")
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let frame = Data(String(repeating: "x", count: 32 * 1024).utf8) + Data("\n".utf8)
        let script = Script(stream: ControlRuntimeStream(next: { _ in frame }, cancel: { cancelled.fulfill() }))
        try await serving(script, events: events) { client, _ in
            let subscription = try await client.subscribe(.live, deadline: Self.soon)
            await self.fulfillment(of: [cancelled], timeout: 10)
            withExtendedLifetime(subscription) {}
        }
        XCTAssertTrue(events.withLockedValue { $0.contains { $0.event == "control.connection_dropped" && $0.detail == "reason=slow_reader" } })
    }

    func testSubscriptionsLeaveRoomForAStop() async throws {
        let operation = ControlOperationID(rawValue: UUID())
        let quiet = ControlRuntimeStream(
            next: { _ in
                try await Task.sleep(for: .seconds(60))
                throw RuntimeWaitEnd.disconnected
            },
            cancel: {}
        )
        try await serving(Script(exchange: { try Self.reply(to: $0, .admission(.accepted(operation))) }, stream: quiet)) { client, _ in
            var open: [RuntimeSubscription] = []
            for _ in 0..<3 { open.append(try await client.subscribe(.live, deadline: Self.soon)) }
            try await Task.sleep(for: .milliseconds(100))
            let extra = try await client.subscribe(.live, deadline: Self.soon)
            let refused = await Self.failure { try await extra.next(Self.soon) }
            XCTAssertEqual(refused, .wire(.subscriberLimit))
            let admission = try await Self.stop(client)
            XCTAssertEqual(admission, .accepted(operation), "open subscriptions must never keep a Stop out (#587)")
            open.forEach { $0.cancel() }
        }
    }

    func testTheServerWaitsForFramesInShortTurns() async throws {
        let asked = expectation(description: "the server waits for a frame")
        let longest = NIOLockedValueBox<Duration?>(nil)
        let stream = ControlRuntimeStream(
            next: { deadline in
                longest.withLockedValue { $0 = deadline.remaining(at: ContinuousClock.now) }
                asked.fulfill()
                throw RuntimeWaitEnd.disconnected
            },
            cancel: {}
        )
        try await serving(Script(stream: stream)) { client, _ in
            let subscription = try await client.subscribe(.live, deadline: Self.soon)
            await self.fulfillment(of: [asked], timeout: 10)
            subscription.cancel()
        }
        let wait = try XCTUnwrap(longest.withLockedValue { $0 })
        XCTAssertLessThan(wait, .seconds(61), "the service sleeps until this deadline, and a cancelled sleep stays in memory until then (#587)")
    }

    func testACancelledWaitLeavesTheNextFrameToRead() async throws {
        let gate = Gate()
        let script = Script(stream: ControlRuntimeStream(
            next: { _ in
                await gate.wait()
                return Data("later\n".utf8)
            },
            cancel: {}
        ))
        let server = try makeServer(script)
        try server.start()
        let transport = ControlSocketTransport(path: path)
        let stream = try await transport.openStream(try Self.subscribeFrame(), limits: try Self.frameLimits(), deadline: Self.soon)
        let waiting = Task { try await stream.next(Self.soon) }
        waiting.cancel()
        let first = await waiting.result
        XCTAssertThrowsError(try first.get()) { XCTAssertEqual($0 as? RuntimeWaitEnd, .cancelled) }
        gate.open()
        let next = try await stream.next(Self.soon)
        XCTAssertEqual(next, Data("later\n".utf8))
        stream.cancel()
        await server.stop()
    }

    func testAWaitTheMacSleptThroughMovesNothing() async throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[1]) }
        // The clock jumps as it does over a sleep. The Dispatch timer does not notice.
        let slept = NIOLockedValueBox(Duration.zero)
        let connection = try ControlSocketConnection(
            adopting: pair[0], limits: try Self.frameLimits(), now: { ContinuousClock.now.advanced(by: slept.withLockedValue { $0 }) }
        )
        let deadline = Self.soon
        let reading = Task { try await connection.readFrame(deadline: deadline) }
        try await Task.sleep(for: .milliseconds(50))
        slept.withLockedValue { $0 = .seconds(3_600) }
        XCTAssertEqual(write(pair[1], "late\n", 5), 5)
        let late = await reading.result
        XCTAssertThrowsError(try late.get()) { XCTAssertEqual($0 as? RuntimeWaitEnd, .deadlineExpired) }
        let next = try await connection.readFrame(deadline: .after(.seconds(3_610), from: ContinuousClock.now))
        XCTAssertEqual(next, Data("late\n".utf8))
        connection.close()
    }

    func testAnExpiredReadLeavesAFrameThatAlreadyArrived() async throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[1]) }
        let connection = try ControlSocketConnection(adopting: pair[0], limits: try Self.frameLimits())
        XCTAssertEqual(write(pair[1], "one\ntwo\nthree\n", 14), 14)
        let first = try await connection.readFrame(deadline: Self.soon)
        XCTAssertEqual(first, Data("one\n".utf8))
        do {
            let late = try await connection.readFrame(deadline: .after(.zero, from: ContinuousClock.now))
            XCTFail("a read past its deadline took \(late), so the subscription would miss that frame")
        } catch {
            XCTAssertEqual(error as? RuntimeWaitEnd, .deadlineExpired)
        }
        let second = try await connection.readFrame(deadline: Self.soon)
        XCTAssertEqual(second, Data("two\n".utf8))
        connection.close()
        do {
            let late = try await connection.readFrame(deadline: Self.soon)
            XCTFail("a closed connection still returned \(late)")
        } catch {
            XCTAssertEqual(error as? RuntimeWaitEnd, .disconnected)
        }
    }

    func testAnEndedWaitLeavesNothingBehindUntilItsDeadline() async throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[1]) }
        let connection = try ControlSocketConnection(adopting: pair[0], limits: try Self.frameLimits())
        let farAway = RuntimeDeadline.after(.seconds(86_400), from: ContinuousClock.now)
        func endWaits(_ count: Int) async {
            for _ in 0..<count {
                let wait = Task { try await connection.readFrame(deadline: farAway) }
                wait.cancel()
                _ = await wait.result
                // The frame ends a wait that has started its timer.
                _ = write(pair[1], "x\n", 2)
                _ = try? await connection.readFrame(deadline: farAway)
            }
        }
        await endWaits(100)
        let before = Self.liveAllocations()
        await endWaits(3_000)
        let kept = Self.liveAllocations() - before
        XCTAssertLessThan(kept, 1_500, "3,000 ended waits kept \(kept) allocations. Each subscription waits a year, so a timer that outlives its wait grows without a bound. End the timer with the wait (#587).")
        connection.close()
    }

    func testAStopLeavesAReplacementSocketAlone() async throws {
        let server = try makeServer(Script())
        try server.start()
        try FileManager.default.removeItem(atPath: path)
        try Data("not ours".utf8).write(to: URL(fileURLWithPath: path))
        await server.stop()
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("not ours".utf8), "the server removes only the file it made (#483)")
    }

    func testASocketLeftByACrashIsReplaced() throws {
        let first = try RuntimeSocketFile(path: path)
        // What the kernel does when the process dies: the descriptors close and both files stay.
        close(first.listener)
        first.releaseLock()
        let second = try RuntimeSocketFile(path: path)
        XCTAssertTrue(second.replacedStale)
        XCTAssertNil(second.removeFile())
        close(second.listener)
        second.releaseLock()
        let third = try RuntimeSocketFile(path: path)
        XCTAssertFalse(third.replacedStale)
        XCTAssertNil(third.removeFile())
        close(third.listener)
    }

    func testACrashBeforeTheSocketReachesItsPathIsCleared() throws {
        let other = directory.appendingPathComponent("other").path
        let crashed = try RuntimeSocketFile(path: other)
        close(crashed.listener)
        try FileManager.default.moveItem(atPath: other, toPath: path + ".new")
        let file = try RuntimeSocketFile(path: path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".new"))
        XCTAssertNil(file.removeFile())
        close(file.listener)
    }

    func testALiveServerWithAFullQueueKeepsItsSocket() throws {
        // Another program's server, which does not know the lock file. It refuses the next connection exactly as a dead one would.
        let foreign = try RuntimeSocketFile(path: directory.appendingPathComponent("foreign").path)
        defer { close(foreign.listener) }
        try FileManager.default.moveItem(atPath: directory.appendingPathComponent("foreign").path, toPath: path)
        var waiting: [ControlSocketConnection] = []
        while waiting.count < 200 {
            do {
                waiting.append(try ControlSocketConnection.connect(to: path, limits: try Self.frameLimits(), deadline: Self.soon))
            } catch {
                XCTAssertEqual((error as? POSIXError)?.code, .ECONNREFUSED)
                break
            }
        }
        XCTAssertLessThan(waiting.count, 200, "the queue must be full for this test to mean anything")
        XCTAssertThrowsError(try RuntimeSocketFile(path: path)) { XCTAssertEqual($0 as? RuntimeSocketError, .occupied(self.path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        waiting.forEach { $0.close() }
    }

    func testAPathTooLongForASocketSaysSo() throws {
        let long = "/tmp/" + String(repeating: "d", count: 120)
        let server = RuntimeSocketServer(path: long, transport: Script(), limits: try Self.limits(), emit: { _ in })
        XCTAssertThrowsError(try server.start()) { XCTAssertEqual($0 as? RuntimeSocketError, .pathTooLong(long)) }
    }

    // MARK: - Support

    private static var soon: RuntimeDeadline { .after(.seconds(10), from: ContinuousClock.now) }

    private static func frameLimits() throws -> ControlFrameLimits { try ControlFrameLimits(maxFrameBytes: 64 * 1024) }

    private static func limits() throws -> RuntimeSocketLimits {
        RuntimeSocketLimits(
            maxConnections: 4, maxSubscriptions: 3, requestFrame: try ControlFrameLimits(maxFrameBytes: 4096), replyFrame: try frameLimits(),
            requestTime: .seconds(5), answerTime: .seconds(30), writeTime: .milliseconds(500), drainTime: .milliseconds(500)
        )
    }

    private func makeServer(_ script: Script, events: NIOLockedValueBox<[RuntimeEvent]> = .init([])) throws -> RuntimeSocketServer {
        RuntimeSocketServer(path: path, transport: script, limits: try Self.limits()) { event in events.withLockedValue { $0.append(event) } }
    }

    private func serving(
        _ script: Script,
        events: NIOLockedValueBox<[RuntimeEvent]> = .init([]),
        _ body: (any RuntimeClient, RuntimeSocketServer) async throws -> Void
    ) async throws {
        let server = try makeServer(script, events: events)
        try server.start()
        let client = try makeFramedRuntimeClient(
            transport: ControlSocketTransport(path: path), limits: try Self.frameLimits(), wireBudgetCap: .seconds(30)
        )
        do {
            try await body(client, server)
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    private static func stop(_ client: any RuntimeClient, request: ControlRequestID = ControlRequestID(rawValue: UUID())) async throws -> ControlAdmission {
        try await client.submit(
            .stop(.proxy), requestID: request, expectedIncarnation: ControlHostIncarnation(rawValue: UUID()), deadline: soon
        )
    }

    private static func failure<Value>(_ work: () async throws -> Value) async -> RuntimeClientError? {
        do {
            _ = try await work()
            return nil
        } catch {
            return error as? RuntimeClientError
        }
    }

    private static func liveAllocations() -> Int {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        return Int(statistics.blocks_in_use)
    }

    private static func eventually(_ condition: () -> Bool) async throws {
        let giveUp = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < giveUp else { return XCTFail("the condition did not hold within 10 seconds") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func subscribeFrame() throws -> Data {
        let request = ControlRuntimeRequest(budget: try ControlWireBudget(5_000), call: .subscribe(.live))
        return try ControlRuntimeCodec.encodeFrame(
            ControlRuntimeMessage(correlation: ControlRequestID(rawValue: UUID()), body: .request(request)), limits: try frameLimits()
        )
    }

    private static func reply(to request: Data, _ response: ControlRuntimeResponse) throws -> Data {
        let limits = try ControlFrameLimits(maxFrameBytes: 64 * 1024)
        let correlation = try ControlRuntimeCodec.decodeFullFrame(request, limits: limits).correlation
        return try ControlRuntimeCodec.encodeFrame(ControlRuntimeMessage(correlation: correlation, body: .response(response)), limits: limits)
    }

    /// A service that answers every request the same way.
    private struct Script: ControlRuntimeTransport {
        var exchange: @Sendable (Data) async throws -> Data = { _ in throw ControlRuntimeTransportFailure.notSent(.disconnected) }
        var stream: ControlRuntimeStream?

        func exchange(_ request: Data, limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> Data {
            try await exchange(request)
        }

        func openStream(_ request: Data, limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> ControlRuntimeStream {
            guard let stream else { throw ControlRuntimeTransportFailure.notSent(.disconnected) }
            return stream
        }
    }

    /// Holds its waiters until it is opened, and lets every later one through.
    private final class Gate: Sendable {
        private let state = NIOLockedValueBox<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

        func wait() async {
            await withCheckedContinuation { continuation in
                let isOpen = state.withLockedValue { state in
                    if !state.open { state.waiters.append(continuation) }
                    return state.open
                }
                if isOpen { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLockedValue { state in
                defer { state = (true, []) }
                return state.waiters
            }
            waiters.forEach { $0.resume() }
        }
    }
}
