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
        try await explained { try await whileBusy { try await client.readSnapshot(deadline: after(Self.answerTime)) } }
    }

    /// Starts everything the settings turn on, and returns the modules that run because of it.
    func start() async throws -> [ControlModule] {
        let snapshot = try await status()
        let outcome = try await explained {
            try await self.outcome(of: try await submit(.startRuntime(ifLifecycleRevision: snapshot.stamp.lifecycleRevision), at: snapshot), at: snapshot)
        }
        guard case .configurationSettled(let receipt) = outcome else { throw ControlSessionError(Self.describe(outcome)) }
        let failed = receipt.modules.filter { ![.started, .notConfigured].contains($0.result) }
        guard failed.isEmpty else {
            let modules = failed.map { "\($0.module.rawValue) (\($0.result.rawValue))" }.joined(separator: ", ")
            throw ControlSessionError("Conduit did not start everything: \(modules). Run pmctl status for the reason.")
        }
        return receipt.modules.filter { $0.result == .started }.map(\.module)
    }

    /// Stops everything and changes no setting. It is sent whatever the status shows: a Start that is admitted and not launched yet still
    /// shows as stopped, and only a Stop keeps it from going ahead.
    ///
    /// `pm-proxy` ends with its Stop, so a host that is gone once a Stop may have arrived can have stopped. A host removes its socket only
    /// when everything is down. One that was killed leaves it there, and launchd may be starting another.
    ///
    /// False when everything is down and Conduit could not record it, so its next launch starts everything again (decision 0081).
    func stop() async throws -> Bool {
        let snapshot = try await status()
        var sent = false
        do {
            let operation = try await submit(.stopRuntime, at: snapshot) { sent = true }
            // A newer Stop that took this one's place stops the same modules.
            switch try await outcome(of: operation, at: snapshot) {
            case .completed(let completion): return completion.result != .stopUnsaved
            case .superseded: return true
            case let other: throw ControlSessionError("Conduit did not stop everything: \(Self.describe(other))")
            }
        } catch let error as RuntimeClientError where sent && error.meansHostIsGone {
            guard try await socketIsRemoved() else {
                throw ControlSessionError("Conduit no longer answers and did not confirm the stop. Run pmctl status to see whether it runs.")
            }
            return true
        } catch {
            throw explain(error)
        }
    }

    private func socketIsRemoved() async throws -> Bool {
        let deadline = after(Self.answerTime)
        while FileManager.default.fileExists(atPath: socketPath) {
            guard deadline.remaining(at: .now) > .zero else { return false }
            try await Task.sleep(for: Self.pollInterval)
        }
        return true
    }

    /// Applies the settings files. False when Conduit is stopped, so the settings it read wait for the next Start.
    func reload() async throws -> Bool {
        let snapshot = try await status()
        let deadline = after(Self.answerTime)
        var answer = try await run(.reload, at: snapshot)
        // Another reload or save holds the settings files. This one read nothing, so it waits for its turn.
        while answer == .reload(.refused(.busy)), deadline.remaining(at: .now) > .zero {
            try await Task.sleep(for: Self.pollInterval)
            answer = try await run(.reload, at: snapshot)
        }
        guard case .reload(let result) = answer else { throw Self.unexpectedAnswer }
        switch result {
        case .refused(.busy):
            throw ControlSessionError("Conduit is still reading or saving its settings. Try again.")
        case .adopted(.reconcileAttempted):
            return true
        case .adopted(.held(_, .stopFenced)):
            return false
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

    /// Sends one command, once. When its answer is lost, asks which admission the host recorded for it. `sent` runs once the command may
    /// have arrived.
    private func submit(
        _ command: ControlRuntimeCommand, at snapshot: ControlRuntimeSnapshot, sent: () -> Void = {}
    ) async throws -> ControlOperationID {
        let request = ControlRequestID(rawValue: UUID())
        let incarnation = snapshot.stamp.incarnation
        let admission: ControlAdmission
        do {
            admission = try await whileBusy {
                let answer = try await client.submit(
                    command, requestID: request, expectedIncarnation: incarnation, deadline: after(Self.answerTime)
                )
                // Every place for a command is taken. The host records no such refusal, so it is as busy as one with no room to answer.
                if answer == .rejected(.queueFull) { throw RuntimeClientError.wire(.busy) }
                return answer
            }
            sent()
        } catch let error as RuntimeClientError {
            guard case .admissionUnknown = error else { throw error }
            sent()
            switch try await client.lookupAdmission(of: request, expectedIncarnation: incarnation, deadline: after(Self.answerTime)) {
            case .admission(let recorded): admission = recorded
            case .unknown: throw error
            }
        }
        switch admission {
        case .accepted(let operation), .joined(let operation): return operation
        case .rejected(.staleRevision): throw ControlSessionError("Another Start, Stop or settings change came first. Run pmctl status, then try again.")
        case .rejected(let code): throw ControlSessionError("\(code.humanDescription) (\(code.rawValue))")
        }
    }

    /// Asks again while the host has no room. A busy host admitted nothing, so asking again is safe.
    private func whileBusy<Value>(_ ask: () async throws -> Value) async throws -> Value {
        let deadline = after(Self.answerTime)
        while true {
            do {
                return try await ask()
            } catch RuntimeClientError.wire(.busy) where deadline.remaining(at: .now) > .zero {
                try await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    private func outcome(of operation: ControlOperationID, at snapshot: ControlRuntimeSnapshot) async throws -> ControlOperationOutcome {
        let deadline = after(Self.commandTime)
        while deadline.remaining(at: .now) > .zero {
            let answerBy = after(min(Self.answerTime, deadline.remaining(at: .now)))
            let lookup = try await whileBusy {
                try await client.outcome(of: operation, expectedIncarnation: snapshot.stamp.incarnation, deadline: answerBy)
            }
            switch lookup {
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
        case .wire(.busy): "Conduit is busy with other requests. Try again."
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
