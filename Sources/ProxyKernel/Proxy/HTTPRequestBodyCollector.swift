// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1

/// Per-request disk spool handle owned by `HTTPRequestBodyCollector`.
///
/// Conformed to by `SpooledHTTPRequestBody` in production and by promise-gated
/// fakes in `EmbeddedChannel` tests.
package protocol RequestBodySpool: AnyObject, Sendable {
    func append(_ buffer: ByteBuffer, eventLoop: EventLoop) -> EventLoopFuture<Void>
    func finalize(eventLoop: EventLoop) -> EventLoopFuture<HTTPRequestBody>
    func cleanup()
}

/// Creates a spool file containing `initialBody` and returns its handle on
/// `eventLoop`.
package typealias RequestBodySpoolFactory = @Sendable (
    _ initialBody: ByteBuffer,
    _ eventLoop: EventLoop,
    _ reportHousekeepingFailure: @escaping @Sendable (RequestBodySpoolHousekeepingFailure) -> Void
) -> EventLoopFuture<any RequestBodySpool>

/// Finalized result for a single HTTP request's body.
///
/// Separating `.writeFailed` from `.finalizeFailed` guarantees each failure is
/// reported once: a write failure already logged `request.body_spool_failed`,
/// cleaned up its spool, and closed the client channel at the failing link,
/// whereas a finalization failure still needs to report and answer 500.
package enum RequestBodyOutcome: Sendable {
    case body(HTTPRequestBody?)
    case tooLarge
    case writeFailed
    case finalizeFailed(any Error)
}

/// Loop-confined per-request HTTP body accumulator.
///
/// Each `.head` begins a fresh `PendingRequest` value, and `.end` moves it out
/// of the collector before asynchronous finalization (#428). An overlapping
/// second request decoded in the same read or a later read cannot observe,
/// clear, or overwrite an earlier request's buffered bytes, disk spool, size
/// limit, or error attribution.
///
/// Threading the spool handle through `EventLoopFuture<any RequestBodySpool>`
/// keeps spool ownership linear: an `append` can only run with the spool
/// produced by `create` (or the preceding `append`), and cleanup on failure,
/// cancellation, or size-limit rejection runs only after in-flight disk writes
/// settle.
package final class HTTPRequestBodyCollector {
    /// Value-type state for the currently decoding HTTP request. Never captured
    /// by an asynchronous closure.
    package struct PendingRequest {
        package let head: HTTPRequestHead
        let exchange: ProxyExchange?
        fileprivate let target: String
        fileprivate var state: BodyState

        /// Releases any buffered bytes and schedules deterministic cleanup of
        /// any in-flight spool once its queued writes settle.
        package mutating func cancel(_ reason: RequestFailureClass = .client) {
            exchange?.finish(.failed(reason))
            switch state {
            case .empty, .buffering:
                state = .empty
            case .spooling(let chain, _):
                state = .empty
                chain.whenSuccess { $0.cleanup() }
            case .tooLarge(let draining):
                state = .empty
                draining?.whenSuccess { $0.cleanup() }
            }
        }
    }

    fileprivate enum BodyState {
        case empty
        case buffering(ByteBuffer)
        case spooling(EventLoopFuture<any RequestBodySpool>, storedBytes: Int)
        case tooLarge(draining: EventLoopFuture<any RequestBodySpool>?)
    }

    package static let defaultSpoolFactory: RequestBodySpoolFactory = { initialBody, eventLoop, reportFailure in
        SpooledHTTPRequestBody.create(
            initialBody: initialBody,
            eventLoop: eventLoop,
            reportFailure: reportFailure
        ).map { $0 as any RequestBodySpool }
    }

    private var currentRequest: PendingRequest?
    private var pendingBodyWrites = 0
    private let spoolFactory: RequestBodySpoolFactory
    private let onWriteFailure: @Sendable (String, any Error, Channel) -> Void
    private let onHousekeepingFailure: @Sendable (RequestBodySpoolHousekeepingFailure) -> Void

    package init(
        spoolFactory: @escaping RequestBodySpoolFactory = HTTPRequestBodyCollector.defaultSpoolFactory,
        onWriteFailure: @escaping @Sendable (String, any Error, Channel) -> Void,
        onHousekeepingFailure: @escaping @Sendable (RequestBodySpoolHousekeepingFailure) -> Void
    ) {
        self.spoolFactory = spoolFactory
        self.onWriteFailure = onWriteFailure
        self.onHousekeepingFailure = onHousekeepingFailure
    }

    /// Starts collecting body chunks for a newly decoded request head.
    package func beginRequest(head: HTTPRequestHead, exchange: ProxyExchange? = nil) {
        currentRequest?.cancel()
        currentRequest = PendingRequest(
            head: head, exchange: exchange,
            target: SensitiveValueSanitizer.observableTarget(head.uri),
            state: .empty
        )
    }

    /// Appends a decoded body chunk to the current request, spilling to disk
    /// once the in-memory budget is exceeded and pausing socket reads until all
    /// queued disk writes on the connection settle.
    package func appendBody(
        _ buffer: ByteBuffer,
        maxBufferedBytes: Int,
        maxSpooledBytes: Int,
        channel: Channel,
        eventLoop: EventLoop
    ) {
        eventLoop.assertInEventLoop()
        guard buffer.readableBytes > 0, var request = currentRequest else { return }
        // Move `request` out of `self` before mutating a `.buffering`
        // `ByteBuffer` so its backing storage stays uniquely referenced and
        // appends in O(1) amortized time instead of copying up to 16 MiB per
        // chunk.
        currentRequest = nil
        defer { currentRequest = request }

        let readableBytes = buffer.readableBytes
        request.exchange?.sent(readableBytes)
        switch request.state {
        case .tooLarge:
            return

        case .empty:
            guard readableBytes <= maxSpooledBytes else {
                request.state = .tooLarge(draining: nil)
                return
            }
            if readableBytes <= maxBufferedBytes {
                request.state = .buffering(buffer)
                return
            }
            let created = startSpooling(
                initialBody: buffer,
                target: request.target, exchange: request.exchange,
                channel: channel,
                eventLoop: eventLoop
            )
            request.state = .spooling(created, storedBytes: readableBytes)

        case .buffering(var buffered):
            request.state = .empty
            let newTotal = buffered.readableBytes + readableBytes
            guard newTotal <= maxSpooledBytes else {
                request.state = .tooLarge(draining: nil)
                return
            }
            buffered.writeImmutableBuffer(buffer)
            if newTotal <= maxBufferedBytes {
                request.state = .buffering(buffered)
                return
            }
            let created = startSpooling(
                initialBody: buffered,
                target: request.target, exchange: request.exchange,
                channel: channel,
                eventLoop: eventLoop
            )
            request.state = .spooling(created, storedBytes: newTotal)

        case .spooling(let chain, let storedBytes):
            let newTotal = storedBytes + readableBytes
            guard newTotal <= maxSpooledBytes else {
                request.state = .tooLarge(draining: chain)
                return
            }
            let target = request.target
            let exchange = request.exchange
            let onWriteFailure = self.onWriteFailure
            let appended = chain.flatMap { spool in
                spool.append(buffer, eventLoop: eventLoop)
                    .hop(to: eventLoop)
                    .map { spool }
                    .flatMapErrorThrowing { error in
                        spool.cleanup()
                        exchange?.finish(.failed(.local))
                        onWriteFailure(target, error, channel)
                        throw error
                    }
            }
            trackPendingWrite(appended, channel: channel, eventLoop: eventLoop)
            request.state = .spooling(appended, storedBytes: newTotal)
        }
    }

    /// Moves ownership of the currently decoding request out of the collector.
    package func takeCurrentRequest() -> PendingRequest? {
        let request = currentRequest
        currentRequest = nil
        return request
    }

    /// Cancels and drops any unfinalized request (for example on disconnect).
    package func cancelCurrentRequest() {
        currentRequest?.cancel()
        currentRequest = nil
    }

    /// Finalizes a request moved out by `takeCurrentRequest()`.
    ///
    /// The returned future always succeeds with a `RequestBodyOutcome`.
    package func finalize(
        _ request: PendingRequest,
        eventLoop: EventLoop
    ) -> EventLoopFuture<RequestBodyOutcome> {
        switch request.state {
        case .empty:
            return eventLoop.makeSucceededFuture(.body(nil))

        case .buffering(let buffer):
            let body: HTTPRequestBody? = buffer.readableBytes > 0 ? .memory(buffer) : nil
            return eventLoop.makeSucceededFuture(.body(body))

        case .tooLarge(let draining):
            guard let draining else {
                return eventLoop.makeSucceededFuture(.tooLarge)
            }
            return draining.map { spool in
                spool.cleanup()
                return RequestBodyOutcome.tooLarge
            }.recover { _ in
                // An earlier write failed, reported `request.body_spool_failed`,
                // and closed the client connection; do not answer 413 on top of it.
                .writeFailed
            }

        case .spooling(let chain, _):
            return chain.flatMap { spool in
                spool.finalize(eventLoop: eventLoop)
                    .hop(to: eventLoop)
                    .map { RequestBodyOutcome.body($0) }
                    .flatMapErrorThrowing { error in
                        spool.cleanup()
                        return RequestBodyOutcome.finalizeFailed(error)
                    }
            }.recover { _ in
                // A `create` or `append` failure already reported once,
                // cleaned up, and closed the client connection at the failing link.
                .writeFailed
            }
        }
    }

    private func startSpooling(
        initialBody: ByteBuffer,
        target: String, exchange: ProxyExchange?,
        channel: Channel,
        eventLoop: EventLoop
    ) -> EventLoopFuture<any RequestBodySpool> {
        let onWriteFailure = self.onWriteFailure
        let created = spoolFactory(initialBody, eventLoop, onHousekeepingFailure)
            .hop(to: eventLoop)
            .flatMapErrorThrowing { error -> any RequestBodySpool in
                exchange?.finish(.failed(.local))
                onWriteFailure(target, error, channel)
                throw error
            }
        trackPendingWrite(created, channel: channel, eventLoop: eventLoop)
        return created
    }

    private func trackPendingWrite(
        _ future: EventLoopFuture<any RequestBodySpool>,
        channel: Channel,
        eventLoop: EventLoop
    ) {
        eventLoop.assertInEventLoop()
        pendingBodyWrites += 1
        channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        future.hop(to: eventLoop).assumeIsolated().whenComplete { _ in
            self.pendingBodyWrites -= 1
            if self.pendingBodyWrites == 0 && channel.isActive {
                channel.setOption(ChannelOptions.autoRead, value: true).whenFailure { _ in }
            }
        }
    }
}
