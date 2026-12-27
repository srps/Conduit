// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import ProxyKernel

/// Turns periodic memory readings into events. The first reading is the baseline, taken one interval after the start so that
/// launch work has settled. Each further `warningStep` above it warns once.
struct MemoryGrowthCheck: Sendable {
    static let warningStep: UInt64 = 50 * 1_048_576

    private var baseline: ProcessMemory?
    private var stepsReported: UInt64 = 0
    private var readFailureReported = false

    init() {}

    /// The event for one reading, or nil for a repeated read failure.
    mutating func record(_ reading: Result<ProcessMemory, any Error>, uptime: TimeInterval) -> RuntimeEvent? {
        switch reading {
        case .failure(let error):
            guard !readFailureReported else { return nil }
            readFailureReported = true
            let code = (error as? ProcessMemory.ReadFailure).map { "\($0.code)" } ?? "other"
            return RuntimeEvent(kind: .health, event: "observability.memory_unreadable", detail: "code=\(code)")
        case .success(let memory):
            readFailureReported = false
            let baseline = self.baseline ?? memory
            self.baseline = baseline
            let growth = memory.footprintBytes > baseline.footprintBytes ? memory.footprintBytes - baseline.footprintBytes : 0
            let steps = growth / Self.warningStep
            let grew = steps > stepsReported
            stepsReported = max(steps, stepsReported)
            return RuntimeEvent(
                kind: .health, event: grew ? "observability.memory_grew" : "observability.memory_checked",
                detail: "footprintMB=\(Self.megabytes(memory.footprintBytes)) baselineMB=\(Self.megabytes(baseline.footprintBytes))"
                    + " heapMB=\(Self.megabytes(memory.heapBytes)) heapBlocks=\(memory.heapBlocks)"
                    + " baselineHeapBlocks=\(baseline.heapBlocks) uptimeHours=\(Int(uptime / 3600))")
        }
    }

    private static func megabytes(_ bytes: UInt64) -> UInt64 { bytes / 1_048_576 }
}

/// When and how the host reads its own memory. Package so that `pm-sim` can pass one; a test passes a short interval and scripted readings.
package struct MemoryCheckSchedule: Sendable {
    package let interval: Duration
    package let read: @Sendable () throws -> ProcessMemory

    package init(interval: Duration, read: @escaping @Sendable () throws -> ProcessMemory) {
        self.interval = interval
        self.read = read
    }

    package static let standard = MemoryCheckSchedule(interval: .seconds(3600), read: ProcessMemory.current)

    /// Answers each footprint once, then fails every read. For tests and the simulator.
    package static func scripted(footprintsMB: [UInt64], interval: Duration = .milliseconds(10)) -> MemoryCheckSchedule {
        let remaining = NIOLockedValueBox(footprintsMB)
        return MemoryCheckSchedule(interval: interval) {
            guard let megabytes = remaining.withLockedValue({ $0.isEmpty ? nil : $0.removeFirst() }) else {
                throw ProcessMemory.ReadFailure(code: KERN_FAILURE)
            }
            return ProcessMemory(footprintBytes: megabytes * 1_048_576, heapBytes: 0, heapBlocks: 0)
        }
    }
}
