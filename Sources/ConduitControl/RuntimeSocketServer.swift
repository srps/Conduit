// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

/// Every bound of one socket server.
package struct RuntimeSocketLimits: Sendable {
    /// Connections served at once. At the limit the server stops accepting, and the kernel holds the next clients.
    package let maxConnections: Int
    /// Subscriptions among them, which last as long as their clients want. It is less than `maxConnections`, and every other connection
    /// ends within the bounds below, so a Stop always gets a place.
    package let maxSubscriptions: Int
    /// The largest request and the largest reply or stream frame.
    package var requestFrame: ControlFrameLimits
    package var replyFrame: ControlFrameLimits
    /// How long a client may take to send its whole request.
    package var requestTime: Duration
    /// The longest a request may run, whatever budget it names.
    package var answerTime: Duration
    /// How long a client may take to receive one frame. A subscriber that stops reading is dropped after it.
    package var writeTime: Duration
    /// How long `stop` lets requests already running finish, so a Stop or a quit is still answered.
    package var drainTime: Duration

    package init(
        maxConnections: Int, maxSubscriptions: Int, requestFrame: ControlFrameLimits, replyFrame: ControlFrameLimits,
        requestTime: Duration, answerTime: Duration, writeTime: Duration, drainTime: Duration
    ) {
        precondition(
            maxSubscriptions >= 0 && maxSubscriptions < maxConnections,
            "\(maxSubscriptions) subscriptions could hold all \(maxConnections) connections of the control socket, and a Stop could then never "
                + "connect (#587). Pass a maxConnections above maxSubscriptions."
        )
        self.maxConnections = maxConnections
        self.maxSubscriptions = maxSubscriptions
        self.requestFrame = requestFrame
        self.replyFrame = replyFrame
        self.requestTime = requestTime
        self.answerTime = answerTime
        self.writeTime = writeTime
        self.drainTime = drainTime
    }

    /// The bounds that match a service profile. Connections cover every lane of the service twice, so a full service still has room to
    /// tell the next client that it is busy.
    package init(profile: RuntimeServiceProfile) throws {
        self.init(
            maxConnections: 32, maxSubscriptions: profile.limits.subscriberLimit,
            requestFrame: try ControlFrameLimits(maxFrameBytes: profile.limits.maxRequestBytes),
            replyFrame: try ControlFrameLimits(maxFrameBytes: profile.limits.maxReplyBytes),
            requestTime: .seconds(2), answerTime: profile.wireBudgetCap, writeTime: .seconds(5), drainTime: .seconds(2)
        )
    }
}

/// Serves a control transport on a Unix socket (decision 0078). It moves frames and decides nothing about commands.
///
/// A connection carries one request. An exchange is answered and closed. A subscription stays open until either side ends it. Only
/// processes of the same user are served. A request the server cannot read is answered with its stable code. A request that may have
/// been admitted but has no answer is closed without one, so the client looks it up and never sends it again.
package final class RuntimeSocketServer: @unchecked Sendable {
    private enum Phase {
        /// Nothing has reached the service. `stop` ends it at once.
        case interruptible
        /// The service has the request. `stop` waits for its answer, up to the drain bound.
        case answering
        /// An open subscription. `stop` ends it at once.
        case streaming
    }

    private struct Connection {
        let task: Task<Void, Never>
        var phase = Phase.interruptible
    }

    private enum State {
        case idle
        case listening(RuntimeSocketFile)
        case stopping(RuntimeSocketFile)
        case stopped
    }

    private let path: String
    private let transport: any ControlRuntimeTransport
    private let limits: RuntimeSocketLimits
    private let emit: @Sendable (RuntimeEvent) -> Void
    private let queue = DispatchQueue(label: "conduit.control-socket.server")
    private let turnedAwayLock = NSLock()
    /// When each kind of refused client was last reported, and how many were not since. Its keys are the fixed details below.
    private var turnedAway: [String: (reported: ContinuousClock.Instant, suppressed: Int)] = [:]

    // Everything below belongs to `queue`.
    private var state = State.idle
    private var acceptSource: (any DispatchSourceRead)?
    private var accepting = false
    /// Set while the process has no descriptor to accept with.
    private var acceptPaused = false
    private var listenerOpen = false
    private var connections: [Int: Connection] = [:]
    private var nextConnection = 0
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    package init(
        path: String,
        transport: any ControlRuntimeTransport,
        limits: RuntimeSocketLimits,
        emit: @escaping @Sendable (RuntimeEvent) -> Void
    ) {
        self.path = path
        self.transport = transport
        self.limits = limits
        self.emit = emit
    }

    /// Opens the socket. Call it once. Throws a `RuntimeSocketError`, and nothing is then left open. A started server must be stopped.
    package func start() throws {
        try queue.sync {
            guard case .idle = state else { preconditionFailure("A control socket server starts once. Make a new one to serve again.") }
            let file = try RuntimeSocketFile(path: path)
            let source = DispatchSource.makeReadSource(fileDescriptor: file.listener, queue: queue)
            source.setEventHandler { [self] in acceptWaiting() }
            source.setCancelHandler { [self] in
                close(file.listener)
                listenerOpen = false
                finishStopping()
            }
            state = .listening(file)
            acceptSource = source
            listenerOpen = true
            emit(RuntimeEvent(kind: .lifecycle, event: "control.socket_listening", detail: "replaced_stale=\(file.replacedStale)"))
            updateAccepting()
        }
    }

    /// Closes the socket and returns once every connection has ended and the path is free. Idempotent.
    package func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { self.beginStopping(continuation) }
        }
    }

    // MARK: - Accepting

    private func acceptWaiting() {
        guard case .listening(let file) = state else { return }
        while connections.count < limits.maxConnections {
            let descriptor = accept(file.listener, nil, nil)
            if descriptor >= 0 {
                admit(descriptor)
                continue
            }
            let code = errno
            switch code {
            case EAGAIN, EINTR, ECONNABORTED:
                break
            default:
                // The waiting client keeps the source ready, so trying again at once would spin.
                emit(RuntimeEvent(kind: .connection, event: "control.accept_failed", detail: "errno=\(code)"))
                acceptPaused = true
                queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.acceptPaused = false
                    self?.updateAccepting()
                }
            }
            break
        }
        updateAccepting()
    }

    private func updateAccepting() {
        guard let acceptSource, case .listening = state else { return }
        let wanted = !acceptPaused && connections.count < limits.maxConnections
        guard wanted != accepting else { return }
        accepting = wanted
        if wanted { acceptSource.resume() } else { acceptSource.suspend() }
    }

    private func admit(_ descriptor: Int32) {
        let socket: ControlSocketConnection
        do {
            socket = try ControlSocketConnection(adopting: descriptor, limits: limits.requestFrame)
        } catch {
            // Setting options fails only when the client already left.
            return dropped("setup_failed")
        }
        guard socket.peerIsSameUser else {
            socket.close()
            return dropped("user_not_verified")
        }
        let id = nextConnection
        nextConnection += 1
        connections[id] = Connection(task: Task {
            await self.serve(socket, id: id)
            socket.close()
            self.queue.async { self.finish(id) }
        })
    }

    private func finish(_ id: Int) {
        connections[id] = nil
        updateAccepting()
        finishStopping()
    }

    // MARK: - One connection

    private func serve(_ socket: ControlSocketConnection, id: Int) async {
        let request: Data
        do {
            request = try await socket.readFrame(deadline: after(limits.requestTime))
        } catch RuntimeWaitEnd.invalidReply {
            return await refuse(.frameTooLarge, on: socket)
        } catch RuntimeWaitEnd.deadlineExpired {
            return dropped("request_timeout")
        } catch {
            return
        }
        let message: ControlRuntimeMessage
        do {
            message = try ControlRuntimeCodec.decodeFullFrame(request, limits: limits.requestFrame)
        } catch {
            return await refuse((error as? ControlRuntimeWireError)?.code ?? .malformedMessage, on: socket)
        }
        guard case .request(let envelope) = message.body else {
            return await refuse(.unknownCommand, on: socket)
        }
        if case .subscribe = envelope.call {
            await stream(request, correlation: message.correlation, on: socket, id: id)
        } else {
            await answer(request, correlation: message.correlation, on: socket, id: id)
        }
    }

    private func answer(_ request: Data, correlation: ControlRequestID, on socket: ControlSocketConnection, id: Int) async {
        guard enter(.answering, id) else { return }
        do {
            let reply = try await transport.exchange(request, limits: limits.replyFrame, deadline: after(limits.answerTime))
            await write(reply, on: socket)
        } catch {
            await answer(failure: error, correlation: correlation, on: socket)
        }
    }

    private func stream(_ request: Data, correlation: ControlRequestID, on socket: ControlSocketConnection, id: Int) async {
        guard enter(.streaming, id) else { return await refuse(.subscriberLimit, correlation: correlation, on: socket) }
        let stream: ControlRuntimeStream
        do {
            stream = try await transport.openStream(request, limits: limits.replyFrame, deadline: after(limits.answerTime))
        } catch {
            return await answer(failure: error, correlation: correlation, on: socket)
        }
        defer { stream.cancel() }
        await withTaskGroup(of: Void.self) { group in
            // The client sends nothing more, so any end of this read means that it left.
            group.addTask { _ = try? await socket.readFrame(deadline: Self.never) }
            group.addTask { await self.pump(stream, to: socket) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Writes each frame as the client takes the one before. A slow client holds only its own subscription, and the service bounds that.
    private func pump(_ stream: ControlRuntimeStream, to socket: ControlSocketConnection) async {
        while !Task.isCancelled {
            do {
                let frame = try await stream.next(after(Self.pullWindow))
                guard await write(frame, on: socket) else { return }
            } catch RuntimeWaitEnd.deadlineExpired {
                continue
            } catch RuntimeWaitEnd.transportBusy {
                // Another client's ended wait still holds the lane. It consumed nothing, so ask again shortly.
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            } catch {
                return
            }
        }
    }

    /// Tells the client when its request was certainly not admitted. After anything else the connection closes without an answer.
    private func answer(failure: any Error, correlation: ControlRequestID, on socket: ControlSocketConnection) async {
        guard case .notSent(let end)? = failure as? ControlRuntimeTransportFailure else { return }
        switch end {
        case .transportBusy: await refuse(.busy, correlation: correlation, on: socket)
        case .deadlineExpired: await refuse(.deadlineExpired, correlation: correlation, on: socket)
        case .invalidReply: await refuse(.malformedMessage, correlation: correlation, on: socket)
        case .cancelled, .disconnected: return
        }
    }

    private func refuse(_ code: ControlRuntimeErrorCode, correlation: ControlRequestID = .unreadable, on socket: ControlSocketConnection) async {
        reportTurnedAway("control.request_refused", "code=\(code.rawValue)")
        do {
            let message = ControlRuntimeMessage(correlation: correlation, body: .response(.failure(code)))
            await write(try ControlRuntimeCodec.encodeFrame(message, limits: limits.replyFrame), on: socket)
        } catch {
            dropped("reply_not_encodable")
        }
    }

    @discardableResult
    private func write(_ frame: Data, on socket: ControlSocketConnection) async -> Bool {
        do {
            try await socket.writeFrame(frame, deadline: after(limits.writeTime))
            return true
        } catch {
            if (error as? ControlSocketConnection.WriteFailure)?.end == .deadlineExpired { dropped("slow_reader") }
            return false
        }
    }

    private func dropped(_ reason: String) {
        reportTurnedAway("control.connection_dropped", "reason=\(reason)")
    }

    /// Reports each kind at most once a minute. A client chooses how often to retry, and it must not push everything else out of the log.
    private func reportTurnedAway(_ event: String, _ detail: String) {
        let now = ContinuousClock.now
        let suppressed: Int? = turnedAwayLock.withLock {
            if let last = turnedAway[detail], last.reported.duration(to: now) < .seconds(60) {
                turnedAway[detail] = (last.reported, last.suppressed + 1)
                return nil
            }
            defer { turnedAway[detail] = (now, 0) }
            return turnedAway[detail]?.suppressed ?? 0
        }
        guard let suppressed else { return }
        emit(RuntimeEvent(kind: .connection, event: event, detail: suppressed == 0 ? detail : "\(detail) suppressed=\(suppressed)"))
    }

    private func after(_ duration: Duration) -> RuntimeDeadline {
        .after(duration, from: ContinuousClock.now)
    }

    /// How long one wait for a frame lasts before the next begins. The service's timer is a task sleep, and a cancelled one stays in memory
    /// until it would have ended, so a wait of a year would leave memory behind for every frame sent (#587).
    private static let pullWindow = Duration.seconds(30)

    /// The deadline of a read that only the connection's end should finish.
    private static var never: RuntimeDeadline { .after(.seconds(365 * 24 * 3_600), from: ContinuousClock.now) }

    // MARK: - Stopping

    /// Marks what the connection does now. False when it may not: the server is stopping, or every subscription place is taken.
    private func enter(_ phase: Phase, _ id: Int) -> Bool {
        queue.sync {
            guard case .listening = state else { return false }
            if phase == .streaming, connections.values.count(where: { $0.phase == .streaming }) >= limits.maxSubscriptions { return false }
            connections[id]?.phase = phase
            return true
        }
    }

    private func beginStopping(_ waiter: CheckedContinuation<Void, Never>) {
        switch state {
        case .idle, .stopped:
            state = .stopped
            waiter.resume()
        case .stopping:
            stopWaiters.append(waiter)
        case .listening(let file):
            stopWaiters.append(waiter)
            state = .stopping(file)
            if let code = file.removeFile() {
                emit(RuntimeEvent(kind: .lifecycle, event: "control.socket_not_removed", detail: "errno=\(code)"))
            }
            // A suspended source never delivers its cancel handler.
            if !accepting { acceptSource?.resume() }
            acceptSource?.cancel()
            acceptSource = nil
            for connection in connections.values where connection.phase != .answering { connection.task.cancel() }
            queue.asyncAfter(deadline: .now() + limits.drainTime / .seconds(1)) { [weak self] in
                self?.connections.values.forEach { $0.task.cancel() }
            }
        }
    }

    private func finishStopping() {
        guard case .stopping(let file) = state, !listenerOpen, connections.isEmpty else { return }
        state = .stopped
        file.releaseLock()
        emit(RuntimeEvent(kind: .lifecycle, event: "control.socket_closed"))
        let waiters = stopWaiters
        stopWaiters = []
        waiters.forEach { $0.resume() }
    }
}
