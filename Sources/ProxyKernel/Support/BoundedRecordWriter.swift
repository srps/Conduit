// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers

/// Limits include the batch currently blocked in storage, not just waiting records.
package struct RecordWriterLimits: Sendable {
    package var maxPendingRecords: Int = 4096
    package var maxPendingBytes: Int = 4 * 1_048_576
    package var maxBatchRecords: Int = 128
    package var maxBatchBytes: Int = 256 * 1024
    package init() {}
}

package struct RecordWriterStatistics: Sendable, Codable, Equatable {
    package var pendingRecords = 0
    package var pendingBytes = 0
    package var writtenRecords: UInt64 = 0
    package var droppedRecords: UInt64 = 0
    package var failedRecords: UInt64 = 0
    package var flushTimeouts: UInt64 = 0
}

/// One scheduled drain owns all I/O. Producers never enqueue one closure per record.
/// Overflow drops the incoming record and increments a queryable loss counter.
package final class BoundedRecordWriter: @unchecked Sendable {
    private struct State {
        var pending: [Data] = []
        var draining = false
        var statistics = RecordWriterStatistics()
    }
    private let state = NIOLockedValueBox(State())
    private let queue = DispatchQueue(label: "conduit.observability-writer", qos: .utility)
    private let drained: DispatchGroup
    private let waiter: RecordDrainWaiter
    private let limits: RecordWriterLimits
    private let write: @Sendable ([Data]) throws -> Void
    private let reportFailure: @Sendable (String) -> Void

    /// `onDrainCleanup` is a test seam: it runs when the last notify and timer body have ended, after any drain outcome.
    package convenience init(limits: RecordWriterLimits = .init(),
                             write: @escaping @Sendable ([Data]) throws -> Void,
                             reportFailure: @escaping @Sendable (String) -> Void,
                             onDrainCleanup: (@Sendable () -> Void)? = nil) {
        self.init(limits: limits, write: write, reportFailure: reportFailure, onDrainCleanup: onDrainCleanup,
                  drainTimerSlots: 1, drainSleep: nil)
    }

    /// `drainTimerSlots` bounds the drain's timer bodies (see `RecordDrainWaiter`). Test seam, internal so only
    /// `@testable` tests reach it: `drainSleep` replaces the drain timer's sleep when set.
    init(limits: RecordWriterLimits,
         write: @escaping @Sendable ([Data]) throws -> Void,
         reportFailure: @escaping @Sendable (String) -> Void,
         onDrainCleanup: (@Sendable () -> Void)?,
         drainTimerSlots: Int,
         drainSleep: (@Sendable (ContinuousClock.Instant) async throws -> Void)?) {
        precondition(limits.maxPendingRecords > 0 && limits.maxPendingBytes > 0)
        precondition(limits.maxBatchRecords > 0 && limits.maxBatchBytes > 0)
        let group = DispatchGroup()
        drained = group
        if let drainSleep {
            waiter = RecordDrainWaiter(group: group, timerSlots: drainTimerSlots, onCleanup: onDrainCleanup,
                                       sleep: drainSleep)
        } else {
            waiter = RecordDrainWaiter(group: group, timerSlots: drainTimerSlots, onCleanup: onDrainCleanup)
        }
        self.limits = limits
        self.write = write
        self.reportFailure = reportFailure
    }

    package var statistics: RecordWriterStatistics { state.withLockedValue { $0.statistics } }

    package func recordDrop() {
        state.withLockedValue { $0.statistics.droppedRecords &+= 1 }
    }

    /// False when the record was dropped, which the statistics count.
    @discardableResult
    package func append(_ data: Data) -> Bool {
        let schedule = state.withLockedValue { value -> Bool? in
            guard value.statistics.pendingRecords < limits.maxPendingRecords,
                  data.count <= limits.maxBatchBytes,
                  data.count <= limits.maxPendingBytes - value.statistics.pendingBytes else {
                value.statistics.droppedRecords &+= 1
                return nil
            }
            value.pending.append(data)
            value.statistics.pendingRecords += 1
            value.statistics.pendingBytes += data.count
            guard !value.draining else { return false }
            value.draining = true
            drained.enter()
            return true
        }
        if schedule == true { queue.async { [self] in drain() } }
        return schedule != nil
    }

    /// A timeout does not cancel an OS write already in progress. Memory stays bounded
    /// and the caller can finish shutdown without waiting for an unresponsive device.
    @discardableResult
    package func flush(timeout: TimeInterval = 2) -> Bool {
        precondition(timeout.isFinite && timeout >= 0)
        let completed = drained.wait(timeout: .now() + timeout) == .success
        if !completed { state.withLockedValue { $0.statistics.flushTimeouts &+= 1 } }
        return completed
    }

    /// Awaits the queued records without blocking the caller, until the absolute `deadline`. A timeout is counted
    /// as a flush timeout. See `RecordDrainWaiter` for what a timed-out, busy or cancelled wait leaves registered.
    package func drain(until deadline: ContinuousClock.Instant) async -> RecordDrainOutcome {
        let outcome = await waiter.drain(until: deadline)
        if outcome == .timedOut { state.withLockedValue { $0.statistics.flushTimeouts &+= 1 } }
        return outcome
    }

    private func drain() {
        while true {
            let batch = state.withLockedValue { value -> [Data] in
                guard !value.pending.isEmpty else {
                    value.draining = false
                    drained.leave()
                    return []
                }
                var count = 0
                var bytes = 0
                for record in value.pending.prefix(limits.maxBatchRecords) {
                    guard record.count <= limits.maxBatchBytes - bytes else { break }
                    count += 1
                    bytes += record.count
                }
                let result = Array(value.pending.prefix(count))
                value.pending.removeFirst(count)
                return result
            }
            guard !batch.isEmpty else { return }
            var failed = false
            do { try write(batch) }
            catch {
                failed = true
                reportFailure(error.localizedDescription)
            }
            state.withLockedValue { value in
                value.statistics.pendingRecords -= batch.count
                value.statistics.pendingBytes -= batch.reduce(0) { $0 + $1.count }
                if failed { value.statistics.failedRecords &+= UInt64(batch.count) }
                else { value.statistics.writtenRecords &+= UInt64(batch.count) }
            }
        }
    }
}

/// What a rotation keeps of the generation it ends.
package enum RecordFileRetention: Sendable {
    /// The ended generation is discarded: the file is emptied.
    case currentOnly
    /// The ended generation is renamed to `<file>.1`, replacing the one there, so a rotation never leaves the
    /// records before it unreadable. At most two generations exist, each at most `maxBytes`.
    case previousGeneration
}

/// Writes one current generation and rotates it at a record boundary when the next record would pass `maxBytes`;
/// `retention` says whether the ended generation survives as `<file>.1`. It never loads a file into memory. A
/// generation found at open with a torn tail, or larger than `maxBytes`, is discarded rather than kept, whatever
/// the retention. The destination guard admits each path before anything is created or renamed there, and every
/// opened descriptor before any truncate or write (#222).
package final class RotatingRecordFile: @unchecked Sendable {
    private let fileURL: URL
    private let maxBytes: Int
    private let retention: RecordFileRetention
    private let destinationGuard: any RecordFileDestinationGuarding
    private let counters = NIOLockedValueBox((bytes: UInt64(0), rotations: UInt64(0)))
    package var bytesWritten: UInt64 { counters.withLockedValue { $0.bytes } }
    package var rotationCount: UInt64 { counters.withLockedValue { $0.rotations } }

    package init(fileURL: URL, maxBytes: Int, retention: RecordFileRetention,
                 destinationGuard: any RecordFileDestinationGuarding) {
        precondition(maxBytes > 0)
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        self.retention = retention
        self.destinationGuard = destinationGuard
    }

    /// Where `.previousGeneration` keeps the generation a rotation ended.
    package static func previousGenerationURL(of fileURL: URL) -> URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".1")
    }

    // Called only by the owning writer's serial drain.
    package func append(_ records: [Data]) throws {
        try destinationGuard.admit(destination: fileURL)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        var handle = try openCurrent()
        do {
            var offset = try handle.seekToEnd()
            if offset > 0 {
                try handle.seek(toOffset: offset - 1)
                let tail = try handle.read(upToCount: 1)
                if offset > UInt64(maxBytes) || tail?.first != 0x0A {
                    // A prior crash may leave a partial record. Retire that
                    // generation rather than gluing new JSON onto its torn tail.
                    try handle.truncate(atOffset: 0)
                    counters.withLockedValue { $0.rotations &+= 1 }
                    offset = 0
                }
                try handle.seek(toOffset: offset)
            }
            var buffer = Data()
            for record in records {
                precondition(record.count <= maxBytes)
                if offset + UInt64(buffer.count) + UInt64(record.count) > UInt64(maxBytes) {
                    if let next = try endGeneration(handle, unwritten: &buffer) {
                        let ended = handle
                        handle = next
                        try ended.close()
                    }
                    offset = 0
                }
                buffer.append(record)
            }
            try write(buffer, to: handle)
            try handle.close()
        } catch {
            // Preserve the original failure; closing a failed descriptor is best effort.
            do { try handle.close() } catch { /* Original I/O failure is reported by the writer. */ }
            throw error
        }
    }

    private func openCurrent() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forUpdating: fileURL)
        do {
            try destinationGuard.admit(openedDescriptor: handle.fileDescriptor, destination: fileURL)
        } catch {
            do { try handle.close() } catch { /* The refusal is the failure to report. */ }
            throw error
        }
        return handle
    }

    private func write(_ buffer: Data, to handle: FileHandle) throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        counters.withLockedValue { $0.bytes &+= UInt64(buffer.count) }
    }

    /// Ends the current generation. Returns a handle on the next one, empty, when the ended file stays open as
    /// `<file>.1` and the caller closes it; nil when `handle` was emptied in place and goes on as the next.
    private func endGeneration(_ handle: FileHandle, unwritten buffer: inout Data) throws -> FileHandle? {
        defer { buffer.removeAll(keepingCapacity: true) }
        switch retention {
        case .currentOnly:
            // This generation is being discarded; do not write bytes only to truncate them.
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
            counters.withLockedValue { $0.rotations &+= 1 }
            return nil
        case .previousGeneration:
            try write(buffer, to: handle)
            let previous = Self.previousGenerationURL(of: fileURL)
            try destinationGuard.admit(destination: previous)
            guard rename(fileURL.path, previous.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            counters.withLockedValue { $0.rotations &+= 1 }
            try destinationGuard.admit(destination: fileURL)
            return try openCurrent()
        }
    }
}
