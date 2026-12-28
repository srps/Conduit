// SPDX-License-Identifier: Apache-2.0
import Combine
import Foundation
import XCTest
@testable import ProxyKernel
@testable import Conduit

@MainActor
final class LogViewFilterTests: XCTestCase {
    func testOneOpenViewFollowsSameCountBatchesAndClear() {
        let store = AppLogStore(destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        store.minBufferedLevel = .info
        let view = LogView(logStore: store)
        var changes = 0
        let observation = store.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }

        var next = 0
        for size in [2_000, 257, 257, 2_000] {
            // Hold main while the producer fills the hand-off. The last line
            // on main appends the batch and itself in one published mutation.
            changes = 0
            let batch = next..<(next + size)
            let ready = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                for index in batch.dropLast() { store.log(.info, "row \(index)") }
                ready.signal()
            }
            guard ready.wait(timeout: .now() + 5) == .success else {
                return XCTFail("the log producer stalled before publishing batch \(batch) (#478)")
            }
            next = batch.upperBound
            store.log(.info, "row \(next - 1)")
            XCTAssertEqual(changes, 1, "publish batch \(batch) once, including a same-size trim (#478)")
            XCTAssertEqual(store.entries.count, 2_000)
            let rows = view.filteredEntries
            XCTAssertEqual(rows.first?.message, "row \(next - 1)", "the newest row is missing after batch \(batch) (#478)")
            XCTAssertEqual(rows.last?.message, "row \(next - 2_000)", "evicted history is still visible after batch \(batch) (#478)")
            XCTAssertTrue(rows.elementsEqual(store.entries.reversed()), "visible rows must match current history (#478)")
            let copied = AppLogStore.formattedText(for: rows)
            let expected = store.entries.reversed().map { $0.formatted() }.joined(separator: "\n")
            XCTAssertTrue(copied == expected, "Copy Filtered must use the visible rows in newest-first order (#478)")
        }
        changes = 0
        store.clearEntries()
        XCTAssertEqual(changes, 1, "clearing history must invalidate the view (#478)")
        XCTAssertTrue(view.filteredEntries.isEmpty)
        XCTAssertTrue(AppLogStore.formattedText(for: view.filteredEntries).isEmpty)
    }


    // MARK: - Reversal

    func testFilterReversesEntries() {
        let entries: [LogEntry] = [
            LogEntry(level: .info, category: .general, message: "first"),
            LogEntry(level: .info, category: .general, message: "second"),
            LogEntry(level: .info, category: .general, message: "third"),
        ]

        let result = LogView.filter(
            entries: entries,
            categories: Set(LogCategory.allCases),
            minimumLevel: .debug,
            search: ""
        )

        XCTAssertEqual(result.map(\.message), ["third", "second", "first"],
                       "Filter must reverse so newest entries appear first (matches list display).")
    }

    // MARK: - Category filter

    func testFilterDropsExcludedCategories() {
        let entries: [LogEntry] = [
            LogEntry(level: .info, category: .auth, message: "auth"),
            LogEntry(level: .info, category: .proxy, message: "proxy"),
            LogEntry(level: .info, category: .pac, message: "pac"),
        ]

        let result = LogView.filter(
            entries: entries,
            categories: [.proxy],
            minimumLevel: .debug,
            search: ""
        )

        XCTAssertEqual(result.map(\.message), ["proxy"])
    }

    // MARK: - Level filter

    func testFilterDropsBelowMinimumLevel() {
        let entries: [LogEntry] = [
            LogEntry(level: .debug, category: .general, message: "debug"),
            LogEntry(level: .info, category: .general, message: "info"),
            LogEntry(level: .warning, category: .general, message: "warning"),
        ]

        let result = LogView.filter(
            entries: entries,
            categories: Set(LogCategory.allCases),
            minimumLevel: .warning,
            search: ""
        )

        XCTAssertEqual(result.map(\.message), ["warning"],
                       "minimumLevel: .warning must drop debug and info.")
    }

    // MARK: - Search substring (case-insensitive)

    func testFilterSubstringIsCaseInsensitive() {
        let entries: [LogEntry] = [
            LogEntry(level: .info, category: .general, message: "Connected to Preset proxy"),
            LogEntry(level: .info, category: .general, message: "DNS resolution failed"),
            LogEntry(level: .info, category: .general, message: "PRESET upstream healthy"),
        ]

        let result = LogView.filter(
            entries: entries,
            categories: Set(LogCategory.allCases),
            minimumLevel: .debug,
            search: "preset"
        )

        XCTAssertEqual(result.count, 2)
        XCTAssertTrue(result.allSatisfy { $0.message.lowercased().contains("preset") })
    }

    func testFilterEmptySearchMatchesAll() {
        let entries: [LogEntry] = (0..<5).map {
            LogEntry(level: .info, category: .general, message: "msg \($0)")
        }

        let result = LogView.filter(
            entries: entries,
            categories: Set(LogCategory.allCases),
            minimumLevel: .debug,
            search: ""
        )

        XCTAssertEqual(result.count, 5)
    }

    // MARK: - Combined filter

    func testFilterAppliesAllConstraintsTogether() {
        let entries: [LogEntry] = [
            LogEntry(level: .debug, category: .auth, message: "kerberos init"),
            LogEntry(level: .warning, category: .auth, message: "kerberos failed"),
            LogEntry(level: .warning, category: .proxy, message: "kerberos hint in proxy"),
            LogEntry(level: .warning, category: .auth, message: "ntlm fallback"),
        ]

        let result = LogView.filter(
            entries: entries,
            categories: [.auth],
            minimumLevel: .warning,
            search: "kerberos"
        )

        // Drop debug (level), drop proxy (category), keep "kerberos failed",
        // drop "ntlm fallback" (no kerberos substring).
        XCTAssertEqual(result.map(\.message), ["kerberos failed"])
        XCTAssertEqual(AppLogStore.formattedText(for: result), entries[1].formatted(),
                       "Copy Filtered must omit the excluded levels, categories and messages (#478)")
    }

    func testFullHistorySearchStaysWithinTheSmokeTestBudget() {
        let entries: [LogEntry] = (0..<2000).map {
            LogEntry(
                level: .info,
                category: LogCategory.allCases[$0 % LogCategory.allCases.count],
                message: "log line \($0) with kerberos token if even=\($0 % 2 == 0)"
            )
        }

        let start = Date()
        let result = LogView.filter(
            entries: entries,
            categories: Set(LogCategory.allCases),
            minimumLevel: .debug,
            search: "kerberos"
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, "Filtering the full log history must remain interactive (#478).")
        XCTAssertEqual(result.count, 2000, "Every entry contains 'kerberos'.")
        XCTAssertEqual(result.first?.id, entries.last?.id)
        XCTAssertEqual(result.last?.id, entries.first?.id)
    }
}
