// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ConduitRuntime
@testable import PlatformMac
@testable import ProxyKernel

final class MemoryGrowthCheckTests: XCTestCase {
    private func reading(_ megabytes: UInt64) -> Result<ProcessMemory, any Error> {
        .success(ProcessMemory(footprintBytes: megabytes * 1_048_576, heapBytes: 1_048_576, heapBlocks: megabytes))
    }

    func testGrowthWarnsOncePerStepAboveTheFirstReading() {
        var check = MemoryGrowthCheck()
        let events = [40, 89, 90, 120, 95, 139, 140, 260, 260].map { check.record(reading($0), uptime: 7200)?.event }
        let ok = "observability.memory_checked", grew = "observability.memory_grew"
        XCTAssertEqual(events, [ok, ok, grew, ok, ok, ok, grew, grew, ok])
    }

    func testAReadingBelowTheBaselineIsNotGrowth() {
        var check = MemoryGrowthCheck()
        _ = check.record(reading(100), uptime: 0)
        XCTAssertEqual(check.record(reading(10), uptime: 0)?.event, "observability.memory_checked")
    }

    func testTheDetailCarriesTheReadingAndItsBaseline() {
        var check = MemoryGrowthCheck()
        _ = check.record(reading(40), uptime: 3600)
        XCTAssertEqual(check.record(reading(90), uptime: 90_000)?.detail,
                       "footprintMB=90 baselineMB=40 heapMB=1 heapBlocks=90 baselineHeapBlocks=40 uptimeHours=25")
    }

    func testAFailedReadIsReportedOncePerStreak() {
        var check = MemoryGrowthCheck()
        let failed: Result<ProcessMemory, any Error> = .failure(ProcessMemory.ReadFailure(code: 5))
        XCTAssertEqual(check.record(failed, uptime: 0)?.detail, "code=5")
        XCTAssertNil(check.record(failed, uptime: 0))
        XCTAssertNotNil(check.record(reading(40), uptime: 0))
        XCTAssertEqual(check.record(failed, uptime: 0)?.event, "observability.memory_unreadable")
    }

    func testTheRealReadingSeesAnAllocation() throws {
        let before = try ProcessMemory.current()
        let block = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1_048_576, alignment: 16)
        memset(block, 1, 64 * 1_048_576)
        let during = try ProcessMemory.current()
        block.deallocate()
        XCTAssertGreaterThan(during.footprintBytes, before.footprintBytes + 32 * 1_048_576)
        XCTAssertGreaterThan(during.heapBytes, before.heapBytes + 32 * 1_048_576)
    }
}
