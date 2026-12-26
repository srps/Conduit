// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ProxyKernel

final class EventLoopBudgetTests: XCTestCase {
    func testCapsLoopsOnManyCoresAndNeverExceedsTheCores() {
        XCTAssertEqual(EventLoopBudget.loopCount(coreCount: 12, environment: [:]), 4)
        XCTAssertEqual(EventLoopBudget.loopCount(coreCount: 2, environment: [:]), 2)
        XCTAssertEqual(EventLoopBudget.loopCount(coreCount: 0, environment: [:]), 1)
    }

    func testLeavesNIOsEnvironmentOverrideInCharge() {
        XCTAssertNil(EventLoopBudget.loopCount(coreCount: 12, environment: ["NIO_SINGLETON_GROUP_LOOP_COUNT": "8"]))
    }
}
