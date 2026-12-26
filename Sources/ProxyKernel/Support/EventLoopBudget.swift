// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore

/// How many event loops the process runs.
///
/// NIO defaults to one per core. Each loop keeps about half a megabyte of fixed
/// buffers once used, and spreading a proxy's light traffic over many loops
/// costs a wakeup per loop. `pm-sim --perf-baseline` moves the same bytes on 4
/// loops as on 12 for well under half the CPU.
package enum EventLoopBudget {
    package static let maximumLoops = 4
    static let overrideVariable = "NIO_SINGLETON_GROUP_LOOP_COUNT"

    /// The count to set, or nil to leave NIO's own environment override in charge.
    package static func loopCount(coreCount: Int, environment: [String: String]) -> Int? {
        environment[overrideVariable] == nil ? max(1, min(maximumLoops, coreCount)) : nil
    }

    /// Call once, from `main`, before anything uses a NIO singleton: NIO traps on a second call and ignores a late one.
    package static func apply() {
        if let count = loopCount(coreCount: System.coreCount, environment: ProcessInfo.processInfo.environment) {
            NIOSingletons.groupLoopCountSuggestion = count
        }
    }
}
