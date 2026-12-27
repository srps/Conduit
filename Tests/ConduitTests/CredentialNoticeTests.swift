// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import Conduit

final class CredentialNoticeTests: XCTestCase {
    func testSnapshotsCannotDoubleSpendAnAttemptWhileAnAnswerIsOut() {
        var notice = CredentialNotice.idle
        notice.changed()
        for attempt in 1...4 {
            XCTAssertEqual(notice.reserve(), attempt)
            for _ in 0..<100 {
                XCTAssertNil(notice.reserve(), "Reserve before scheduling the send. A snapshot during admission must wait (#473).")
            }
            XCTAssertEqual(notice.finished(.refused), attempt < 4 ? .wait : .exhausted)
        }
        XCTAssertNil(notice.reserve(), "One initial send and three refused retries exhaust this change (#473).")
        notice.changed()
        XCTAssertEqual(notice.reserve(), 1)
    }

    func testOnlyTheLatestChangeOutlivesAnOlderAdmission() {
        for answer in [CredentialNotice.Admission.admitted, .refused, .unknown] {
            var notice = CredentialNotice.idle
            notice.changed()
            XCTAssertEqual(notice.reserve(), 1)
            XCTAssertEqual(notice.finished(.refused), .wait)
            XCTAssertEqual(notice.reserve(), 2)
            for _ in 0..<100 {
                notice.changed()
                XCTAssertNil(notice.reserve())
            }
            XCTAssertEqual(notice.finished(answer), .sendLatest)
            XCTAssertEqual(notice.reserve(), 1)
            XCTAssertEqual(notice.finished(.admitted), .wait)
            XCTAssertNil(notice.reserve(), "A stale refusal must never re-arm a successful update (#473).")
        }
    }

    func testUnknownAdmissionIsNeverRepeatedOnASnapshot() {
        var notice = CredentialNotice.idle
        notice.changed()
        XCTAssertEqual(notice.reserve(), 1)
        XCTAssertEqual(notice.finished(.unknown), .wait)
        XCTAssertNil(notice.reserve())
    }
}
