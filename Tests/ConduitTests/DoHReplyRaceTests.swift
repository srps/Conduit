// SPDX-License-Identifier: Apache-2.0
import NIOConcurrencyHelpers
import XCTest
@testable import ProxyKernel

final class DoHReplyRaceTests: XCTestCase {
    func testFailedAttemptsCannotEndTheRaceAheadOfAnAnswer() async {
        for answer: [UInt8]? in [nil, [42]] {
            let result = await withTaskGroup(of: DNSResolutionCore.DoHFetch.self) { group in
                group.addTask { .completed(nil) }
                group.addTask { .completed(answer) }
                return await DNSResolutionCore.firstAnswer(in: &group, attempts: 2)
            }
            XCTAssertEqual(result, answer, "Race both DoH encodings, including a failure before or after a valid answer (#543).")
        }
    }

    func testAStalledPeerIsCancelledAndJoinedAfterTheFirstAnswer() async {
        let cancelled = NIOLockedValueBox(false)
        let result = await withTaskGroup(of: DNSResolutionCore.DoHFetch.self) { group in
            group.addTask {
                do { try await Task.sleep(for: .seconds(2)) }
                catch is CancellationError { cancelled.withLockedValue { $0 = true } }
                catch { XCTFail("Unexpected wait failure in the stalled DoH peer (#543) \(error)") }
                return .completed([99])
            }
            group.addTask { .completed([42]) }
            return await DNSResolutionCore.firstAnswer(in: &group, attempts: 2)
        }
        XCTAssertEqual(result, [42], "Keep the first valid answer even if a cancelled peer returns data (#543).")
        XCTAssertTrue(cancelled.withLockedValue { $0 }, "Bound the drain and join the slow peer before releasing the DoH sessions (#543).")
    }
}
