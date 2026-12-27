// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// What this process holds in memory. Reads its own task only.
package struct ProcessMemory: Sendable, Equatable {
    /// The number Activity Monitor shows as Memory, compressed pages included.
    package let footprintBytes: UInt64
    package let heapBytes: UInt64
    package let heapBlocks: UInt64

    package init(footprintBytes: UInt64, heapBytes: UInt64, heapBlocks: UInt64) {
        self.footprintBytes = footprintBytes
        self.heapBytes = heapBytes
        self.heapBlocks = heapBlocks
    }

    package struct ReadFailure: Error, Equatable {
        package let code: kern_return_t
        package init(code: kern_return_t) { self.code = code }
    }

    package static func current() throws -> ProcessMemory {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let code = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard code == KERN_SUCCESS else { throw ReadFailure(code: code) }
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        return ProcessMemory(
            footprintBytes: info.phys_footprint, heapBytes: UInt64(heap.size_in_use), heapBlocks: UInt64(heap.blocks_in_use))
    }
}
