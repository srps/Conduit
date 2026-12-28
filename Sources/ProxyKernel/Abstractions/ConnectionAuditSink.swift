// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Receives one terminal record per HTTP exchange or tunnel (#434). Calls can arrive
/// concurrently from NIO event loops. File sinks use a bounded writer, tests can record
/// in memory, and the default discarding sink keeps auditing disabled.
package protocol ConnectionAuditSink: Sendable {
    /// Queue the supplied audit record for emission. Returns immediately;
    /// the implementation decides whether to write synchronously, batch,
    /// or flush asynchronously. For the file-backed sink, an explicit
    /// `flush()` (called at daemon shutdown / config reload) waits up to its deadline; false reports incomplete draining.
    func record(_ record: ConnectionAuditRecord)
    var statistics: RecordWriterStatistics { get }
    @discardableResult func flush(timeout: TimeInterval) -> Bool
    /// Awaits queued records, without blocking the caller, until the absolute `deadline`. A sink that queues
    /// nothing answers `.drained` explicitly; a sink that cannot drain asynchronously keeps the default, `.unavailable`.
    func drain(until deadline: ContinuousClock.Instant) async -> RecordDrainOutcome
}

extension ConnectionAuditSink {
    package var statistics: RecordWriterStatistics { .init() }
    @discardableResult package func flush(timeout: TimeInterval = 2) -> Bool { true }
    /// No evidence of draining is available here, so none is reported. This is not a success.
    package func drain(until deadline: ContinuousClock.Instant) async -> RecordDrainOutcome { .unavailable }
}
