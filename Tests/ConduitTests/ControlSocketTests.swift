// SPDX-License-Identifier: Apache-2.0
import ConduitControl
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

    func testAStopOfTheServerStillAnswersTheRequestItIsRunning() async throws {
        let (running, started) = AsyncStream.makeStream(of: Void.self)
        let gate = Gate()
        let socket = path
        let operation = ControlOperationID(rawValue: UUID())
        let script = Script(exchange: { request in
            started.yield()
            await gate.wait()
            return try Self.reply(to: request, .admission(.accepted(operation)))
        })
        try await serving(script) { client, server in
            async let admission = Self.stop(client)
            for await _ in running { break }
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
        let (running, started) = AsyncStream.makeStream(of: Void.self)
        let script = Script(exchange: { _ in
            started.yield()
            try await Task.sleep(for: .seconds(60))
            throw ControlRuntimeTransportFailure.sent(.deadlineExpired)
        })
        try await serving(script) { client, server in
            let request = ControlRequestID(rawValue: UUID())
            async let failure = Self.failure { try await Self.stop(client, request: request) }
            for await _ in running { break }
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
            maxConnections: 4, requestFrame: try ControlFrameLimits(maxFrameBytes: 4096), replyFrame: try frameLimits(),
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
