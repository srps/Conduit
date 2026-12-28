// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ProxyKernel

/// What a lookup that would use a trusted match waits on after a wake or a path change (decision 0061).
final class NetworkTrustHoldTests: XCTestCase {
    func testAnOpenHoldLetsTrustInAtOnce() async {
        let hold = NetworkTrustHold()
        let trusted = await hold.trustInEffect()
        XCTAssertTrue(trusted)
    }

    func testCancellationBeforeLookupTakesPrecedenceOverAnOpenHold() async {
        let hold = NetworkTrustHold()
        let lookup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await hold.trustInEffect()
        }
        let trusted = await lookup.value
        XCTAssertFalse(trusted, "Check cancellation before returning the open decision, even without a wait (#453, decision 0061)")
        XCTAssertEqual(hold.waiterCount, 0)
    }

    func testWithholdingAndOpeningAloneNeverReturnUntrusted() async {
        let hold = NetworkTrustHold()
        let writer = Task.detached {
            for _ in 0..<8192 {
                _ = hold.withhold()
                hold.open()
            }
        }
        for _ in 0..<8192 {
            guard await hold.trustInEffect() else {
                XCTFail("Decide from one phase. A newer hold cannot expire an open lookup without expiry or cancellation (#453, decision 0061)")
                break
            }
        }
        await writer.value
        XCTAssertEqual(hold.waiterCount, 0)
    }

    func testAWaitingLookupGetsTrustWhenTheReadingLands() async throws {
        let hold = NetworkTrustHold()
        _ = hold.withhold()
        let lookup = Task { await hold.trustInEffect() }
        try await waitForWaiters(1, on: hold)

        hold.open()

        let trusted = await lookup.value
        XCTAssertTrue(trusted)
    }

    func testAWaitingLookupGoesOnUntrustedWhenTheHoldExpiresAndLaterOnesDoNotWait() async throws {
        let hold = NetworkTrustHold()
        let generation = hold.withhold()
        let lookup = Task { await hold.trustInEffect() }
        try await waitForWaiters(1, on: hold)

        XCTAssertTrue(hold.expire(generation))

        let first = await lookup.value
        let later = await hold.trustInEffect()
        XCTAssertFalse(first)
        XCTAssertFalse(later, "an expired hold stays withheld until the reading lands")
    }

    func testAnExpiryOvertakenByALaterWithholdingDoesNothing() {
        let hold = NetworkTrustHold()
        let earlier = hold.withhold()
        _ = hold.withhold()

        XCTAssertFalse(hold.expire(earlier))
        XCTAssertEqual(hold.current, .waiting)
    }

    /// A lookup woken by an open waits again when a new withholding came before it ran.
    func testALookupWokenByAnOpenThatANewHoldOvertookWaitsAgain() async throws {
        let hold = NetworkTrustHold()
        _ = hold.withhold()
        let lookup = Task { await hold.trustInEffect() }
        try await waitForWaiters(1, on: hold)

        hold.open()
        let second = hold.withhold()
        try await waitForWaiters(1, on: hold)

        XCTAssertTrue(hold.expire(second))
        let trusted = await lookup.value
        XCTAssertFalse(trusted, "the second hold decided it, not the open it overtook")
    }

    func testACancelledLookupStopsWaitingUntrusted() async throws {
        let hold = NetworkTrustHold()
        _ = hold.withhold()
        let lookup = Task { await hold.trustInEffect() }
        try await waitForWaiters(1, on: hold)

        lookup.cancel()

        let trusted = await lookup.value
        XCTAssertFalse(trusted)
        XCTAssertEqual(hold.current, .waiting, "a cancelled lookup moves nothing")
        XCTAssertEqual(hold.waiterCount, 0)
    }

    private func waitForWaiters(_ count: Int, on hold: NetworkTrustHold) async throws {
        for _ in 0..<500 where hold.waiterCount != count {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(hold.waiterCount, count, "lookups waiting on the hold")
    }
}
