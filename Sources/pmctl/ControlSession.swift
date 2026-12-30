// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation

/// The commands `pmctl` sends to a running Conduit, over its control socket (decision 0078).
struct ControlSession {
    /// How long one answer may take, and how long an admitted command may take to finish.
    private static let answerTime = Duration.seconds(5)
    private static let commandTime = Duration.seconds(30)
    private static let pollInterval = Duration.milliseconds(50)

    private let client: any RuntimeClient
    private let socketPath: String

    init(socketPath: String) throws {
        self.socketPath = socketPath
        client = try makeFramedRuntimeClient(
            transport: ControlSocketTransport(path: socketPath),
            limits: try ControlFrameLimits(maxFrameBytes: ControlSocket.maxReplyBytes),
            wireBudgetCap: Self.commandTime
        )
    }

    func status() async throws -> ControlRuntimeSnapshot {
        try await explained { try await client.readSnapshot(deadline: after(Self.answerTime)) }
    }

    /// Stops every module that runs, the proxy last. False when none does.
    ///
    /// `pm-proxy` ends with its last module and closes the socket only then, so once a Stop was admitted a socket that is gone means that
    /// everything stopped.
    func stop() async throws -> Bool {
        let snapshot = try await status()
        var running: [ControlModule] = []
        if snapshot.tunnelsRunState != .stopped { running.append(.tunnels) }
        if snapshot.dnsRunState != .stopped { running.append(.dns) }
        if snapshot.proxyState != .stopped { running.append(.proxy) }

        var admitted = false
        for module in running {
            do {
                let operation = try await submit(.stop(module), at: snapshot)
                admitted = true
                switch try await outcome(of: operation, at: snapshot) {
                // A newer Stop that took this one's place stops the same module.
                case .completed, .superseded: break
                case let other: throw ControlSessionError("Conduit did not stop its \(module.rawValue): \(Self.describe(other))")
                }
            } catch let error as RuntimeClientError where admitted && error.meansHostIsGone {
                return true
            } catch {
                throw explain(error)
            }
        }
        return !running.isEmpty
    }

    func reload() async throws {
        let snapshot = try await status()
        guard case .reload(let result) = try await run(.reload, at: snapshot) else { throw Self.unexpectedAnswer }
        switch result {
        case .adopted(.reconcileAttempted):
            return
        case .adopted(.superseded):
            throw ControlSessionError("A newer Start or Stop came first, so the settings were read but not applied.")
        case .adopted(.held(_, let reason)):
            throw ControlSessionError("The settings were read but not applied (\(reason.rawValue)).")
        case .refused(let refusal):
            throw ControlSessionError(
                "Conduit refused the new settings (\(refusal.wireReason)) and kept the ones it had. Run pmctl events for the reason."
            )
        }
    }

    /// Tests one upstream by the name `pmctl status` shows, by its host and port, or by its ID in config.json.
    func testUpstream(_ name: String) async throws -> ControlUpstreamProbe {
        let snapshot = try await status()
        guard let id = try await upstreamID(named: name, at: snapshot) else {
            throw ControlSessionError("No upstream that is turned on is called \(name). To test one that is turned off, give its ID from config.json.")
        }
        let reference = ControlUpstreamReference(configRevision: snapshot.stamp.configRevision, upstreamID: id)
        guard case .upstreamProbe(let probe) = try await run(.testUpstream(reference), at: snapshot) else { throw Self.unexpectedAnswer }
        return probe
    }

    // MARK: - Exchanges

    private func upstreamID(named name: String, at snapshot: ControlRuntimeSnapshot) async throws -> ControlUpstreamID? {
        if let id = UUID(uuidString: name) { return ControlUpstreamID(rawValue: id) }
        var cursor: ControlPageCursor?
        repeat {
            let request = ControlPageRequest(expectedIncarnation: snapshot.stamp.incarnation, collection: .upstreamHealth, cursor: cursor)
            let reply = try await explained { try await client.readPage(request, deadline: after(Self.answerTime)) }
            guard case .upstreamHealth(let page) = reply else {
                throw ControlSessionError("Conduit could not list its upstreams. Try again.")
            }
            if let row = page.rows.first(where: { $0.name == name || $0.endpoint == name }) { return row.id }
            cursor = page.nextCursor
        } while cursor != nil
        return nil
    }

    /// Runs one command to its result.
    private func run(_ command: ControlRuntimeCommand, at snapshot: ControlRuntimeSnapshot) async throws -> ControlCommandResult {
        try await explained {
            let settled = try await outcome(of: try await submit(command, at: snapshot), at: snapshot)
            guard case .completed(let completion) = settled else { throw ControlSessionError(Self.describe(settled)) }
            return completion.result
        }
    }

    private func submit(_ command: ControlRuntimeCommand, at snapshot: ControlRuntimeSnapshot) async throws -> ControlOperationID {
        let admission = try await client.submit(
            command, requestID: ControlRequestID(rawValue: UUID()), expectedIncarnation: snapshot.stamp.incarnation,
            deadline: after(Self.answerTime)
        )
        switch admission {
        case .accepted(let operation), .joined(let operation): return operation
        case .rejected(let code): throw ControlSessionError("\(code.humanDescription) (\(code.rawValue))")
        }
    }

    private func outcome(of operation: ControlOperationID, at snapshot: ControlRuntimeSnapshot) async throws -> ControlOperationOutcome {
        let deadline = after(Self.commandTime)
        while deadline.remaining(at: .now) > .zero {
            let answerBy = after(min(Self.answerTime, deadline.remaining(at: .now)))
            switch try await client.outcome(of: operation, expectedIncarnation: snapshot.stamp.incarnation, deadline: answerBy) {
            case .finished(let outcome): return outcome
            case .pending: try await Task.sleep(for: Self.pollInterval)
            case .unknown(let reason): throw ControlSessionError("Conduit no longer knows how the command ended (\(reason.rawValue)).")
            }
        }
        throw ControlSessionError("Conduit accepted the command and is still working on it. Run pmctl status to see the result.")
    }

    private func after(_ duration: Duration) -> RuntimeDeadline { .after(duration, from: .now) }

    // MARK: - Failures

    private static let unexpectedAnswer = ControlSessionError("Conduit answered with the result of another command.")

    private static func describe(_ outcome: ControlOperationOutcome) -> String {
        switch outcome {
        case .failed(let code): "\(code.humanDescription) (\(code.rawValue))"
        case .superseded: "A newer command took its place."
        case .partiallyCompleted: "Only some of it was done."
        case .completed, .configurationSettled, .preferencesSettled: "It ended with an answer pmctl does not know."
        }
    }

    private func explained<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() } catch { throw explain(error) }
    }

    private func explain(_ error: any Error) -> any Error {
        guard let error = error as? RuntimeClientError else { return error }
        let text = switch error {
        case .notSent(.disconnected): "Nothing answers at \(socketPath). Is Conduit running with this state directory?"
        case .wire(.unsupportedVersion): "The running Conduit speaks another version of the control protocol. Use the pmctl that came with it."
        case .wire(.changedIncarnation): "Conduit restarted while the command ran. Run it again."
        case .wire(let code), .localRefusal(let code): "Conduit could not serve the request (\(code.rawValue))."
        case .admissionUnknown: "The answer was lost, so the command may or may not have run. Run pmctl status to check before you try again."
        case .notSent, .readAborted, .unexpectedReply, .streamClosed, .readInProgress: "Conduit did not answer in time. Try again."
        }
        return ControlSessionError(text)
    }
}

struct ControlSessionError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

extension RuntimeClientError {
    /// The process the command was sent to no longer answers, or another one took its place.
    fileprivate var meansHostIsGone: Bool {
        switch self {
        case .notSent(.disconnected), .readAborted(.disconnected), .admissionUnknown(_, .disconnected), .wire(.changedIncarnation): true
        default: false
        }
    }
}
