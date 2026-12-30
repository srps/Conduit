// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import ConduitShared
import Foundation
import NIOConcurrencyHelpers
import ProxyControlBridge
import ProxyKernel

/// `control-socket` (decision 0078): the actual control service, its socket server and the framed client, over real Unix sockets in a
/// scratch directory. The owner is a small in-memory one, so no machine, network or helper is touched.
///
/// It checks a status read and a Stop with its live updates; who may own the socket's path (#483); what a request that cannot be read is
/// told; and that a client that goes silent or leaves gives its place back.
enum ControlSocketScenario {
    @RuntimeActor
    static func run() async throws -> ScenarioResult {
        let began = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ name: String, _ passed: Bool) { assertions.append(.init(name, passed)) }

        // Short on purpose: a socket path holds 103 bytes.
        let scratch = URL(fileURLWithPath: "/tmp/pm-sock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            do { try FileManager.default.removeItem(at: scratch) } catch { print("control-socket: scratch not removed: \(error)") }
        }
        let path = ControlSocket.path(in: scratch)

        let profile = try RuntimeServiceProfile.inProcessApp()
        let owner = Owner()
        let service = RuntimeServiceCore(
            owner: owner, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling(),
            makeOperationID: { ControlOperationID(rawValue: UUID()) }
        )
        owner.changed = { [weak service] in service?.ownerDidChange() }
        let transport = RuntimeInMemoryTransport(core: service, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling())
        // One more place than the subscriptions the service allows, and little patience, so both limits are reached quickly.
        let limits = RuntimeSocketLimits(
            maxConnections: subscriberLimit + 1, maxSubscriptions: subscriberLimit,
            requestFrame: try ControlFrameLimits(maxFrameBytes: 4_096), replyFrame: profile.clientFrameLimits,
            requestTime: .milliseconds(300), answerTime: profile.wireBudgetCap, writeTime: .seconds(5), drainTime: .seconds(2)
        )
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        func makeServer() -> RuntimeSocketServer {
            RuntimeSocketServer(path: path, transport: transport, limits: limits) { event in events.withLockedValue { $0.append(event) } }
        }
        func recorded(_ name: String, _ detail: String? = nil) -> Bool {
            events.withLockedValue { $0.contains { $0.event == name && (detail == nil || $0.detail == detail) } }
        }
        let client = try makeFramedRuntimeClient(
            transport: ControlSocketTransport(path: path), limits: profile.clientFrameLimits, wireBudgetCap: profile.wireBudgetCap
        )

        check("with no server, the client knows that nothing was sent", await failure { try await client.readSnapshot(deadline: soon) } == .notSent(.disconnected))

        // Ownership of the path.
        try Data("mine".utf8).write(to: URL(fileURLWithPath: path))
        check("a file that is not a socket is refused", startFailure(makeServer()) == .occupied(path))
        check("and it is left as it was", try Data(contentsOf: URL(fileURLWithPath: path)) == Data("mine".utf8))
        try FileManager.default.removeItem(atPath: path)
        try bindForeignSocket(at: path)
        check("another program's socket is refused, though it does not answer", startFailure(makeServer()) == .occupied(path))
        try FileManager.default.removeItem(atPath: path)
        check("a server that is killed leaves its socket behind", try killServer(at: path) && FileManager.default.fileExists(atPath: path))
        let server = makeServer()
        try server.start()
        check("the next server replaces it", recorded("control.socket_listening", "replaced_stale=true"))
        check("a second server on the same path is refused", startFailure(makeServer()) == .inUse(path))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        check("only the user can open the socket", mode == 0o600)

        // The protocol, end to end.
        let first = try await client.readSnapshot(deadline: soon)
        check("a status read answers after the refused second server", first.stamp.incarnation == owner.incarnation)
        let updates = try await client.subscribe(.live, deadline: soon)
        let baseline = try await updates.next(soon)
        if case .baseline(let value) = baseline {
            check("a subscription starts with the current state", value.snapshot.stamp == first.stamp)
        } else {
            check("a subscription starts with the current state", false)
        }
        let quiet = await failure { try await updates.next(.after(.milliseconds(50), from: ContinuousClock.now)) }
        check("a wait with nothing to read ends at its deadline", quiet == .readAborted(.deadlineExpired))
        let request = ControlRequestID(rawValue: UUID())
        let admission = try await client.submit(.stop(.proxy), requestID: request, expectedIncarnation: owner.incarnation, deadline: soon)
        var finished = false
        var moved = false
        for _ in 0..<8 where !(finished && moved) {
            switch try await updates.next(soon) {
            case .operationFinished(let end): finished = admission == .accepted(end.operationID)
            case .snapshot(let snapshot): moved = snapshot.stamp.presentationRevision > first.stamp.presentationRevision
            default: break
            }
        }
        check("a Stop is admitted and its end reaches the subscription", finished && owner.stops == 1)
        check("the state it changed reaches the subscription too", moved)

        // Requests the server cannot read.
        check("a frame of another version is told so", try await rawReply(#"{"version":3,"future":true}"#, path) == .unsupportedVersion)
        check("a first-protocol request is told so", try await rawReply(#"{"protocolVersion":1,"command":"status","arguments":[]}"#, path) == .unsupportedVersion)
        check("a frame that is not JSON is told so", try await rawReply("hello", path) == .malformedMessage)
        check("a request over the size limit is told so", try await rawReply(String(repeating: "x", count: 6_000), path) == .frameTooLarge)
        check("each refusal is recorded", recorded("control.request_refused", "code=unsupported_version"))

        // Every subscription place taken, and a Stop still gets through.
        var held: [RuntimeSubscription] = []
        for _ in 1..<subscriberLimit {
            let more = try await client.subscribe(.live, deadline: soon)
            _ = try await more.next(soon)
            held.append(more)
        }
        let crowded = try await client.submit(
            .stop(.proxy), requestID: ControlRequestID(rawValue: UUID()), expectedIncarnation: owner.incarnation, deadline: soon
        )
        if case .accepted = crowded {
            check("a Stop is admitted while every subscription is open", true)
        } else {
            check("a Stop is admitted while every subscription is open", false)
        }
        held.forEach { $0.cancel() }

        // Places are given back. Eight subscribers in a row pass only if each one leaves its place. The server learns that a client left from the socket, so a place may free a moment later.
        var subscribed = 0
        let giveUp = ContinuousClock.now.advanced(by: .seconds(5))
        while subscribed < 8, ContinuousClock.now < giveUp {
            let brief = try await client.subscribe(.live, deadline: soon)
            defer { brief.cancel() }
            switch await failure({ try await brief.next(soon) }) {
            case nil: subscribed += 1
            case .wire(.subscriberLimit)?: try await Task.sleep(for: .milliseconds(10))
            case let other?: throw other
            }
        }
        check("subscribers that leave free their places", subscribed == 8)
        let silent = try (0..<limits.maxConnections).map { _ in try ControlSocketConnection.connect(to: path, limits: limits.replyFrame, deadline: soon) }
        let waited = try await client.readSnapshot(deadline: soon)
        check("clients that connect and say nothing cannot keep others out", waited.stamp.incarnation == owner.incarnation)
        check("and the server records why it dropped them", recorded("control.connection_dropped", "reason=request_timeout"))
        silent.forEach { $0.close() }

        await server.stop()
        check("a stop ends the open subscription", await failure { while true { _ = try await updates.next(soon) } } == .readAborted(.disconnected))
        check("a stop removes the socket", !FileManager.default.fileExists(atPath: path))
        let next = makeServer()
        try next.start()
        check("the next server serves on the same path", try await client.readSnapshot(deadline: soon).stamp.incarnation == owner.incarnation)
        await next.stop()

        return ScenarioResult(
            name: "control-socket", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(began),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            earliestClose: nil, latestClose: nil, assertions: assertions,
            notes: ["real Unix sockets in a scratch directory; no machine, network or helper effects"]
        )
    }

    private static var soon: RuntimeDeadline { .after(.seconds(5), from: ContinuousClock.now) }

    @RuntimeActor
    private static func failure<Value>(_ work: () async throws -> Value) async -> RuntimeClientError? {
        do {
            _ = try await work()
            return nil
        } catch {
            return error as? RuntimeClientError
        }
    }

    private static func startFailure(_ server: RuntimeSocketServer) -> RuntimeSocketError? {
        do {
            try server.start()
            return nil
        } catch {
            return error as? RuntimeSocketError
        }
    }

    /// As many as the app's profile gives the service.
    private static let subscriberLimit = 4
    private static let holderPath = "PM_SIM_CONTROL_SOCKET_HOLDER"

    /// Serves the path in a second process, and kills it as a crash would.
    private static func killServer(at path: String) throws -> Bool {
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--self-test-outcomes", "control-socket-holder"]
        process.environment = ProcessInfo.processInfo.environment.merging([holderPath: path]) { $1 }
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { process.waitUntilExit() }
        // The holder prints one line once it serves. An early exit ends the read instead.
        let ready = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        kill(process.processIdentifier, SIGKILL)
        return ready.hasPrefix("serving")
    }

    /// The second process: serves the named path until it is killed. It gives up after 30 seconds, so a failed parent leaves nothing behind.
    static func hold() async throws {
        guard let path = ProcessInfo.processInfo.environment[holderPath] else {
            throw ScenarioExecutionError(message: "fixture-control-socket-holder is started by control-socket, which names the path in \(holderPath)")
        }
        let profile = try RuntimeServiceProfile.inProcessApp()
        let server = RuntimeSocketServer(path: path, transport: ControlSocketTransport(path: path), limits: try RuntimeSocketLimits(profile: profile)) { _ in }
        try server.start()
        FileHandle.standardOutput.write(Data("serving\n".utf8))
        try await Task.sleep(for: .seconds(30))
        await server.stop()
    }

    /// A socket file no Conduit server made. Nothing answers on it.
    private static func bindForeignSocket(at path: String) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw ControlSocketConnection.posixError(errno) }
    }

    /// Sends one line the client would never write and returns the code it is refused with.
    private static func rawReply(_ line: String, _ path: String) async throws -> ControlRuntimeErrorCode? {
        let limits = try ControlFrameLimits(maxFrameBytes: 64 * 1024)
        let connection = try ControlSocketConnection.connect(to: path, limits: limits, deadline: soon)
        defer { connection.close() }
        try await connection.writeFrame(Data((line + "\n").utf8), deadline: soon)
        let reply = try ControlRuntimeCodec.decodeFullFrame(try await connection.readFrame(deadline: soon), limits: limits)
        guard case .response(.failure(let code)) = reply.body, reply.correlation == .unreadable else { return nil }
        return code
    }

    /// An owner whose only command is Stop. Each Stop moves the presentation revision, as a real one does.
    @RuntimeActor
    private final class Owner: ControlCommandOwner {
        let incarnation = ControlHostIncarnation(rawValue: UUID())
        var changed: () -> Void = {}
        private(set) var stops = 0

        nonisolated init() {}

        func snapshot() -> ControlRuntimeSnapshot? {
            guard let zero = ControlLifecycleRevision(rawValue: 0), let config = ControlConfigRevision(rawValue: 0),
                  let presentation = ControlPresentationRevision(rawValue: stops) else { return nil }
            return try? RuntimeSnapshotControlProjection.snapshot(
                ProxyOrchestratorSnapshot(),
                stamp: ControlRuntimeStamp(
                    incarnation: incarnation, presentationRevision: presentation, configRevision: config, lifecycleRevision: zero
                ),
                profileName: "Scenario",
                collectionRevisions: ControlCollectionRevisions()
            )
        }

        func rowSource(for kind: ControlCollectionKind) -> RuntimeRowSource {
            { budget in RuntimeSnapshotControlProjection.projectRows(kind, from: ProxyOrchestratorSnapshot(), within: budget) }
        }

        func fence(
            _ command: ControlRuntimeCommand, request: ControlRequestID, operation: ControlOperationID, candidate: ControlOperationID?
        ) -> ControlOwnerFenceResult {
            guard case .stop = command else { return .rejected(.notImplemented) }
            return candidate == nil ? .admitted : .joinedCandidate
        }

        func serviceFault(_ fault: ControlServiceFault) {
            print("control-socket: service fault \(fault)")
        }

        func startEffect(_ command: ControlRuntimeCommand, operation: ControlOperationID, report: ControlEffectReport) {
            stops += 1
            changed()
            let revision = ControlPresentationRevision(rawValue: stops) ?? ControlPresentationRevision(rawValue: 0)!
            do {
                report.settled(.completed(try ControlCompletion(command: .stop, presentationRevision: revision, result: .settled)))
            } catch {
                report.settled(.failed(.internalFailure))
            }
            report.quiesced()
        }

        func startPrivateEffect(operation: ControlOperationID, report: ControlEffectReport) {
            report.quiesced()
        }
    }
}
