// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One connected Unix stream socket that carries control frames. The client transport and the socket server use the same type, so there
/// is one place that reads, writes, waits and closes.
///
/// Every wait ends at its deadline, at its task's cancellation, or at the connection's end. A read that ends early keeps the bytes it
/// already has, so the next read receives the frame. A write that ends early leaves part of a frame on the wire, so it ends the
/// connection.
///
/// A deadline counts the time the Mac sleeps, and a Dispatch timer does not. So each wait also compares its deadline with the clock
/// before it takes or sends anything: a wait that slept past its deadline moves no byte, and it ends when its timer or the socket wakes.
///
/// At most one read and one write wait at a time. All state belongs to `queue`, and nothing on it blocks.
package final class ControlSocketConnection: @unchecked Sendable {
    /// How a write ended. `anySent` is false only when no byte left this process.
    package struct WriteFailure: Error, Equatable {
        package let end: RuntimeWaitEnd
        package let anySent: Bool
    }

    /// One read or write in flight. Only `queue` touches it.
    private final class Wait<Value: Sendable>: @unchecked Sendable {
        let deadline: RuntimeDeadline
        var continuation: CheckedContinuation<Value, any Error>?
        var timer: (any DispatchSourceTimer)?
        var cancelledEarly = false

        init(deadline: RuntimeDeadline) {
            self.deadline = deadline
        }
    }

    private struct Output {
        let wait: Wait<Void>
        let bytes: Data
        var sent = 0
    }

    private static let chunkBytes = 16 * 1024

    private let descriptor: Int32
    private let now: @Sendable () -> ContinuousClock.Instant
    private let queue = DispatchQueue(label: "conduit.control-socket.connection")
    private let readSource: any DispatchSourceRead
    private let writeSource: any DispatchSourceWrite
    private var readArmed = false
    private var writeArmed = false

    private var framer: ControlRuntimeLineFramer
    /// Bytes received after the last frame returned. At most one chunk.
    private var unread = Data()
    private var reader: Wait<Data>?
    private var output: Output?
    /// Why no more frames can be read. Set once. The peer can still be answered after a frame that was too large.
    private var readEnded: RuntimeWaitEnd?
    private var closed = false

    /// Takes ownership of a connected descriptor. `limits` bounds each frame read.
    package init(
        adopting descriptor: Int32, limits: ControlFrameLimits, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) throws {
        do {
            try Self.configure(descriptor)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
        self.descriptor = descriptor
        self.now = now
        framer = ControlRuntimeLineFramer(limits: limits)
        readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        writeSource = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        // The descriptor closes only after both sources let go of it, so its number is never reused under a live source.
        let sources = DispatchGroup()
        sources.enter()
        sources.enter()
        readSource.setCancelHandler { sources.leave() }
        writeSource.setCancelHandler { sources.leave() }
        sources.notify(queue: queue) { Darwin.close(descriptor) }
        readSource.setEventHandler { [weak self] in self?.receive() }
        writeSource.setEventHandler { [weak self] in self?.transmit() }
    }

    deinit {
        // No other reference exists, so nothing else can be on the queue for this value.
        shutDown(.disconnected)
    }

    /// Connects to the socket at `path`. Throws a `POSIXError`; no byte was sent.
    package static func connect(to path: String, limits: ControlFrameLimits, deadline: RuntimeDeadline) throws -> ControlSocketConnection {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posixError(errno) }
        let milliseconds = max(0, deadline.remaining(at: ContinuousClock.now) / .milliseconds(1))
        let code = HelperLineIO.connect(
            fd: descriptor, path: path, deadline: HelperLineIO.deadline(afterMilliseconds: Int(min(milliseconds, Double(Int32.max))))
        )
        if let code {
            Darwin.close(descriptor)
            throw posixError(code)
        }
        return try ControlSocketConnection(adopting: descriptor, limits: limits)
    }

    /// Whether the peer runs as this process's user, read from the socket and not from anything the peer sends.
    package var peerIsSameUser: Bool {
        var user: uid_t = 0
        var group: gid_t = 0
        return getpeereid(descriptor, &user, &group) == 0 && user == geteuid()
    }

    // MARK: - Frames

    /// The next complete frame, with its line feed. Throws a `RuntimeWaitEnd`. `disconnected` and `invalidReply` are final; after any other
    /// end the frame is still there for the next read.
    package func readFrame(deadline: RuntimeDeadline) async throws -> Data {
        let wait = Wait<Data>(deadline: deadline)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.beginRead(wait, continuation) }
            }
        } onCancel: {
            queue.async {
                wait.cancelledEarly = true
                self.endRead(wait, .failure(RuntimeWaitEnd.cancelled))
            }
        }
    }

    /// Writes one frame whole. Throws a `WriteFailure`, and the connection has then ended.
    package func writeFrame(_ frame: Data, deadline: RuntimeDeadline) async throws {
        let wait = Wait<Void>(deadline: deadline)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.beginWrite(wait, continuation, frame) }
            }
        } onCancel: {
            queue.async {
                wait.cancelledEarly = true
                self.failWrite(wait, .cancelled)
            }
        }
    }

    /// Ends the connection. A waiting read or write ends as cancelled. Idempotent.
    package func close() {
        queue.async { self.shutDown(.cancelled) }
    }

    // MARK: - Reading

    private func beginRead(_ wait: Wait<Data>, _ continuation: CheckedContinuation<Data, any Error>) {
        if wait.cancelledEarly { return continuation.resume(throwing: RuntimeWaitEnd.cancelled) }
        guard reader == nil else { return continuation.resume(throwing: RuntimeWaitEnd.transportBusy) }
        // Checked before anything is consumed: an expired read leaves a frame that already arrived for the next one.
        guard !hasExpired(wait.deadline) else { return continuation.resume(throwing: RuntimeWaitEnd.deadlineExpired) }
        wait.continuation = continuation
        reader = wait
        // A frame that already arrived is returned even after the peer closed.
        consumeUnread()
        guard reader === wait else { return }
        if let readEnded { return endRead(wait, .failure(readEnded)) }
        wait.timer = startTimer(wait.deadline) { [weak self] in self?.endRead(wait, .failure(RuntimeWaitEnd.deadlineExpired)) }
        guard reader === wait else { return }
        setReadArmed(true)
    }

    private func endRead(_ wait: Wait<Data>, _ result: Result<Data, any Error>) {
        guard reader === wait else { return }
        reader = nil
        setReadArmed(false)
        wait.timer?.cancel()
        wait.timer = nil
        let continuation = wait.continuation
        wait.continuation = nil
        continuation?.resume(with: result)
    }

    private func receive() {
        guard let wait = reader else { return }
        guard !hasExpired(wait.deadline) else { return endRead(wait, .failure(RuntimeWaitEnd.deadlineExpired)) }
        // One chunk per event: the source fires again while more is waiting, and a fast peer cannot hold the queue.
        var chunk = [UInt8](repeating: 0, count: Self.chunkBytes)
        let count = recv(descriptor, &chunk, chunk.count, 0)
        if count > 0 {
            unread.append(contentsOf: chunk[..<count])
            return consumeUnread()
        }
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        shutDown(.disconnected)
    }

    /// Moves unread bytes through the framer until a frame completes for the waiting read.
    private func consumeUnread() {
        guard let wait = reader, !unread.isEmpty else { return }
        do {
            let (step, consumed) = try framer.consume(unread)
            unread = Data(unread.dropFirst(consumed))
            guard case .frame(var frame) = step else { return }
            frame.append(ControlRuntimeCodec.lineFeed)
            endRead(wait, .success(frame))
        } catch {
            // The peer sent more than one frame may hold, so nothing after it can be framed either.
            unread = Data()
            readEnded = .invalidReply
            endRead(wait, .failure(RuntimeWaitEnd.invalidReply))
        }
    }

    // MARK: - Writing

    private func beginWrite(_ wait: Wait<Void>, _ continuation: CheckedContinuation<Void, any Error>, _ frame: Data) {
        func refuse(_ end: RuntimeWaitEnd) { continuation.resume(throwing: WriteFailure(end: end, anySent: false)) }
        if wait.cancelledEarly { return refuse(.cancelled) }
        guard !closed else { return refuse(.disconnected) }
        guard output == nil else { return refuse(.transportBusy) }
        guard !hasExpired(wait.deadline) else { return refuse(.deadlineExpired) }
        wait.continuation = continuation
        output = Output(wait: wait, bytes: frame)
        transmit()
        guard output != nil else { return }
        wait.timer = startTimer(wait.deadline) { [weak self] in self?.failWrite(wait, .deadlineExpired) }
        setWriteArmed(output != nil)
    }

    private func transmit() {
        while let current = output, current.sent < current.bytes.count {
            guard !hasExpired(current.wait.deadline) else { return failWrite(current.wait, .deadlineExpired) }
            let count = current.bytes.withUnsafeBytes { raw in
                send(descriptor, raw.baseAddress!.advanced(by: current.sent), raw.count - current.sent, 0)
            }
            if count > 0 {
                output?.sent += count
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                return failWrite(current.wait, .disconnected)
            }
        }
        guard let wait = output?.wait else { return }
        finishWrite(wait, .success(()))
    }

    private func failWrite(_ wait: Wait<Void>, _ end: RuntimeWaitEnd) {
        guard let current = output, current.wait === wait else { return }
        finishWrite(wait, .failure(WriteFailure(end: end, anySent: current.sent > 0)))
        shutDown(.disconnected)
    }

    private func finishWrite(_ wait: Wait<Void>, _ result: Result<Void, any Error>) {
        output = nil
        setWriteArmed(false)
        wait.timer?.cancel()
        wait.timer = nil
        let continuation = wait.continuation
        wait.continuation = nil
        continuation?.resume(with: result)
    }

    // MARK: - Lifetime

    private func shutDown(_ end: RuntimeWaitEnd) {
        guard !closed else { return }
        closed = true
        // Only the waits this interrupts learn that it was cancelled. To every later call the connection is gone.
        if readEnded == nil { readEnded = .disconnected }
        // Frames that arrived before the peer left are still read. After this side closed, nobody wants them.
        if end == .cancelled { unread = Data() }
        if let wait = output?.wait {
            let anySent = (output?.sent ?? 0) > 0
            finishWrite(wait, .failure(WriteFailure(end: end, anySent: anySent)))
        }
        if let wait = reader { endRead(wait, .failure(end)) }
        // A suspended source never delivers its cancel handler, so both are resumed first.
        setReadArmed(true)
        setWriteArmed(true)
        readSource.cancel()
        writeSource.cancel()
    }

    private func setReadArmed(_ armed: Bool) {
        guard armed != readArmed, !readSource.isCancelled else { return }
        readArmed = armed
        if armed { readSource.resume() } else { readSource.suspend() }
    }

    private func setWriteArmed(_ armed: Bool) {
        guard armed != writeArmed, !writeSource.isCancelled else { return }
        writeArmed = armed
        if armed { writeSource.resume() } else { writeSource.suspend() }
    }

    private func hasExpired(_ deadline: RuntimeDeadline) -> Bool {
        deadline.remaining(at: now()) <= .zero
    }

    /// Runs `expire` on the queue at the deadline, at once when it has passed.
    /// A timer source, because cancelling one frees it at once. A cancelled `asyncAfter` block stays in memory until its deadline, and a
    /// subscription's deadline is a year away.
    private func startTimer(_ deadline: RuntimeDeadline, expire: @escaping () -> Void) -> (any DispatchSourceTimer)? {
        let remaining = deadline.remaining(at: now())
        guard remaining > .zero else {
            expire()
            return nil
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Dispatch counts nanoseconds in 64 bits, so a far deadline is capped.
        timer.schedule(deadline: .now() + min(remaining / .seconds(1), 365 * 24 * 3_600))
        timer.setEventHandler(handler: expire)
        timer.resume()
        return timer
    }

    private static func configure(_ descriptor: Int32) throws {
        // A peer that went away is reported as EPIPE to the write, never as a signal to the process.
        var on: Int32 = 1
        let flags = fcntl(descriptor, F_GETFL)
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
        else { throw posixError(errno) }
    }

    package static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
