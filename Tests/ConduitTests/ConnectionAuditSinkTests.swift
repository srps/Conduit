// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import XCTest
@testable import ProxyKernel

/// The NDJSON fields are a contract with log readers. The file writer keeps complete
/// records within the configured byte limit by trimming the oldest rows first.
final class ConnectionAuditRecordTests: XCTestCase {

    // MARK: - Wire stability

    func testRecordCodableRoundTrip() throws {
        let record = ConnectionAuditRecord(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            clientAddress: "127.0.0.1",
            scheme: .https,
            target: "github.com:443",
            pacDecision: "PROXY proxy.corp:8080",
            chosenUpstream: "Corp@proxy.corp:8080",
            authMethod: "Negotiate",
            bytesSent: 1234,
            bytesReceived: 56789,
            durationMS: 42,
            outcome: .success
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)

        let json = String(data: data, encoding: .utf8) ?? ""
        // Pin the wire field names; any rename here is a breaking change to
        // log-consuming pipelines (Splunk dashboards, pmctl, etc.).
        XCTAssertTrue(json.contains("\"id\""))
        XCTAssertTrue(json.contains("\"timestamp\""))
        XCTAssertTrue(json.contains("\"clientAddress\""))
        XCTAssertTrue(json.contains("\"scheme\""))
        XCTAssertTrue(json.contains("\"target\""))
        XCTAssertTrue(json.contains("\"pacDecision\""))
        XCTAssertTrue(json.contains("\"chosenUpstream\""))
        XCTAssertTrue(json.contains("\"authMethod\""))
        XCTAssertTrue(json.contains("\"bytesSent\""))
        XCTAssertTrue(json.contains("\"bytesReceived\""))
        XCTAssertTrue(json.contains("\"durationMS\""))
        XCTAssertTrue(json.contains("\"outcome\""))

        let decoded = try JSONDecoder().decode(ConnectionAuditRecord.self, from: data)
        XCTAssertEqual(decoded, record)
    }

    func testFailureOutcomeCarriesReason() throws {
        let record = ConnectionAuditRecord(
            id: UUID(),
            timestamp: Date(),
            clientAddress: "10.0.0.5",
            scheme: .http,
            target: "internal.example.com:80",
            pacDecision: nil,
            chosenUpstream: nil,
            authMethod: nil,
            bytesSent: 0,
            bytesReceived: 0,
            durationMS: 1500,
            outcome: .failure(reason: "connect refused")
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)
        let decoded = try JSONDecoder().decode(ConnectionAuditRecord.self, from: data)
        XCTAssertEqual(decoded.outcome, .failure(reason: "connect refused"))
    }

    // MARK: - Optional fields and minimal records

    func testRecordWithOnlyMandatoryFieldsRoundTrips() throws {
        let record = ConnectionAuditRecord(
            id: UUID(),
            timestamp: Date(),
            clientAddress: nil,
            scheme: .connect,
            target: "tls.example:443",
            pacDecision: nil,
            chosenUpstream: nil,
            authMethod: nil,
            bytesSent: 0,
            bytesReceived: 0,
            durationMS: 0,
            outcome: .success
        )

        let data = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(ConnectionAuditRecord.self, from: data)
        XCTAssertEqual(decoded, record)
    }
}

final class FileConnectionAuditSinkTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("audit-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    // MARK: - Basic write semantics

    func testRecordsAreAppendedAsNDJSON() throws {
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 1_000_000, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())

        let r1 = sampleRecord(target: "a.example:443")
        let r2 = sampleRecord(target: "b.example:443")
        sink.record(r1)
        sink.record(r2)
        sink.flush()

        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 2, "Each record is one line of NDJSON")

        let decoded = try lines.map { line in
            try ConnectionAuditRecord.canonicalDecoder.decode(ConnectionAuditRecord.self, from: Data(line.utf8))
        }
        XCTAssertEqual(decoded[0].target, "a.example:443")
        XCTAssertEqual(decoded[1].target, "b.example:443")
    }

    func testEachRecordIsExactlyOneLine() throws {
        // Defensive: even a record carrying a target with embedded newlines
        // must serialize to exactly one line. JSON encoders escape control
        // characters by default; this test pins the assumption so a future
        // encoder swap that drops escaping is caught.
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 1_000_000, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())

        let weird = sampleRecord(target: "host\nwith\nnewlines:443")
        sink.record(weird)
        sink.flush()

        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1, "Embedded newlines must not split the record across NDJSON lines")
    }

    // MARK: - Trim / size cap

    func testFileSizeStaysWithinMaxBytes() throws {
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        // Each sample record serializes to ~280 bytes after newline.
        // Cap at 600 — file should never exceed that even after many
        // writes.
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 600, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        for i in 0..<20 {
            sink.record(sampleRecord(target: "host-\(i):443"))
        }
        sink.flush()
        let size = try fileSize(at: url.path)
        XCTAssertLessThanOrEqual(size, 600, "Post-trim file must respect maxBytes (got \(size))")
    }

    func testTrimPreservesMostRecentRecords() throws {
        // The trim drops the OLDEST records; the newest ones survive.
        // Compliance auditors care about the most recent activity, not
        // the first-ever record from process boot, so this is the right
        // direction.
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 600, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        for i in 0..<20 {
            sink.record(sampleRecord(target: "host-\(i):443"))
        }
        sink.flush()
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(contents.contains("host-19:443"),
                      "Most recent record must survive trim")
        XCTAssertFalse(contents.contains("host-0:443"),
                       "Oldest records must be dropped to stay under maxBytes")
    }

    func testTrimAlignsToNewlineBoundary() throws {
        // After trim, the file must START with a complete record — no
        // partial leading line. Decoding all lines proves no JSON parse
        // errors from a half-truncated record.
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 800, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        for i in 0..<20 {
            sink.record(sampleRecord(target: "host-\(i):443"))
        }
        sink.flush()
        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertFalse(lines.isEmpty, "Trim must leave at least one record")
        for line in lines {
            XCTAssertNoThrow(
                try ConnectionAuditRecord.canonicalDecoder.decode(
                    ConnectionAuditRecord.self,
                    from: Data(line.utf8)
                ),
                "Trim left a partial record: \(line)"
            )
        }
    }

    func testRecordsAreFlushedSynchronouslyOnFlush() throws {
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 1_000_000, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        sink.record(sampleRecord(target: "sync.example:443"))
        sink.flush()
        let contents = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(contents.contains("sync.example:443"),
                      "After flush() the record must be visible on disk")
    }

    // MARK: - Concurrency

    func testConcurrentWritesProduceIntactRecords() throws {
        // Multiple writers can fire from different NIO event loops at the
        // same time. The sink must serialize internally so each line of
        // NDJSON is intact (no interleaved bytes mid-record).
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 5_000_000, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())

        let writeCount = 100
        let group = DispatchGroup()
        for i in 0..<writeCount {
            group.enter()
            let record = sampleRecord(target: "concurrent-\(i):443")
            DispatchQueue.global().async {
                sink.record(record)
                group.leave()
            }
        }
        group.wait()
        sink.flush()

        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, writeCount)
        for line in lines {
            XCTAssertNoThrow(
                try ConnectionAuditRecord.canonicalDecoder.decode(
                    ConnectionAuditRecord.self,
                    from: Data(line.utf8)
                ),
                "Concurrent write produced torn JSON: \(line)"
            )
        }
    }

    // MARK: - Lazy creation

    func testParentDirectoryIsCreatedOnFirstRecord() throws {
        // The sink is often pointed at `$state-dir/audit.ndjson` where
        // the state-dir exists but the audit subdirectory might not.
        // Mirrors `RuntimeEventFileWriter.append` discipline.
        let url = tempDirectory
            .appendingPathComponent("nested")
            .appendingPathComponent("subdir")
            .appendingPathComponent("audit.ndjson")
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 1_000_000, logger: DiscardingLogSink(),
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        sink.record(sampleRecord(target: "lazy.example:443"))
        sink.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "Parent directory + file must be created lazily on first record")
    }

    func testOversizedRecordIsDroppedWithWarning() throws {
        // A single record larger than the entire cap is suspicious; the
        // sink drops it with a warning rather than truncating the cap to
        // a single record.
        let url = tempDirectory.appendingPathComponent("audit.ndjson")
        let logger = RecordingLogSink(minLevel: .debug)
        let sink = FileConnectionAuditSink(fileURL: url, maxBytes: 100, logger: logger,
            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog())
        sink.record(sampleRecord(target: "this.target.is.long.enough.to.exceed.the.tiny.cap:443"))
        sink.flush()
        let warnings = logger.entries().filter { $0.level == .warning }
        XCTAssertFalse(warnings.isEmpty, "Oversized record must surface a warning via the LogSink")
    }

    // MARK: - Helpers

    private func sampleRecord(target: String) -> ConnectionAuditRecord {
        ConnectionAuditRecord(
            id: UUID(),
            timestamp: Date(),
            clientAddress: "127.0.0.1",
            scheme: .https,
            target: target,
            pacDecision: nil,
            chosenUpstream: "TestUpstream@proxy:8080",
            authMethod: "Negotiate",
            bytesSent: 1024,
            bytesReceived: 4096,
            durationMS: 12,
            outcome: .success
        )
    }

    private func fileSize(at path: String) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.size] as? Int) ?? 0
    }
}

final class RecordingConnectionAuditSinkTests: XCTestCase {

    func testRecordsAreCapturedInOrder() {
        let sink = RecordingConnectionAuditSink()
        let r1 = makeRecord(target: "a:443")
        let r2 = makeRecord(target: "b:443")
        sink.record(r1)
        sink.record(r2)

        let captured = sink.records()
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0].target, "a:443")
        XCTAssertEqual(captured[1].target, "b:443")
    }

    func testRecordsAreThreadSafe() {
        let sink = RecordingConnectionAuditSink()
        let count = 200
        let group = DispatchGroup()
        for i in 0..<count {
            group.enter()
            DispatchQueue.global().async {
                // Build the record inline (don't capture `self` through a
                // helper) to keep the closure `@Sendable`-clean.
                sink.record(ConnectionAuditRecord(
                    id: UUID(),
                    timestamp: Date(),
                    clientAddress: nil,
                    scheme: .connect,
                    target: "host-\(i):443",
                    pacDecision: nil,
                    chosenUpstream: nil,
                    authMethod: nil,
                    bytesSent: 0,
                    bytesReceived: 0,
                    durationMS: 0,
                    outcome: .success
                ))
                group.leave()
            }
        }
        group.wait()
        XCTAssertEqual(sink.records().count, count, "All concurrent records must be captured")
    }

    private func makeRecord(target: String) -> ConnectionAuditRecord {
        ConnectionAuditRecord(
            id: UUID(),
            timestamp: Date(),
            clientAddress: nil,
            scheme: .connect,
            target: target,
            pacDecision: nil,
            chosenUpstream: nil,
            authMethod: nil,
            bytesSent: 0,
            bytesReceived: 0,
            durationMS: 0,
            outcome: .success
        )
    }
}

final class DiscardingConnectionAuditSinkTests: XCTestCase {

    func testDiscardingSinkSilentlyAcceptsRecords() {
        let sink = DiscardingConnectionAuditSink()
        // No assertions — the test passes if no crash, no error.
        // The sink exists so the kernel can take `any ConnectionAuditSink`
        // unconditionally and headless / disabled paths inject this no-op.
        sink.record(ConnectionAuditRecord(
            id: UUID(),
            timestamp: Date(),
            clientAddress: nil,
            scheme: .http,
            target: "discarded:80",
            pacDecision: nil,
            chosenUpstream: nil,
            authMethod: nil,
            bytesSent: 0,
            bytesReceived: 0,
            durationMS: 0,
            outcome: .success
        ))
    }
}

/// Terminal state belongs to the exchange. RuntimeHostAuditTests exercises the
/// actual listener and file, including several requests on one client (#434).
final class ProxyExchangeTests: XCTestCase {
    func testHandshakeCountsOnceButTheRecordIncludesIdleTimeUntilTunnelClose() throws {
        let sink = RecordingConnectionAuditSink()
        let closed = NIOLockedValueBox<[UUID]>([])
        let completions = NIOLockedValueBox<[(RequestOutcome, String?)]>([])
        let start = NIODeadline.now()
        let exchange = ProxyExchange(
            scheme: .connect, clientAddress: nil, sink: sink, start: start,
            onClosed: { id in closed.withLockedValue { $0.append(id) } },
            onCompleted: { outcome, endpoint in completions.withLockedValue { $0.append((outcome, endpoint)) } }
        )
        let info = ActiveConnectionInfo(
            id: exchange.id, destination: "example.test:443", upstream: "initial:8080", method: "CONNECT",
            startedAt: exchange.startedAt, lastActivityAt: exchange.startedAt, tunnel: true
        )
        exchange.open(info, pac: .noOpinion, bypass: false)
        exchange.select("initial:8080")
        exchange.established("second:8080", authMethod: "Negotiate")
        XCTAssertEqual(completions.withLockedValue { $0.map(\.0) }, [.succeeded])
        XCTAssertEqual(completions.withLockedValue { $0.map(\.1) }, ["second:8080"])
        XCTAssertTrue(sink.records().isEmpty)
        XCTAssertTrue(closed.withLockedValue { $0.isEmpty })

        exchange.sent(4096)
        exchange.received(16384)
        exchange.tunnelClosed(now: start + .seconds(5))
        exchange.tunnelClosed(now: start + .seconds(6))
        exchange.finish(.failed(.local))
        XCTAssertEqual(closed.withLockedValue { $0 }, [exchange.id])
        XCTAssertEqual(completions.withLockedValue { $0.count }, 1)
        XCTAssertEqual(sink.records().count, 1)
        let row = try XCTUnwrap(sink.records().first)
        XCTAssertEqual(row.id, exchange.id)
        XCTAssertEqual(row.timestamp, exchange.startedAt)
        XCTAssertNil(row.clientAddress)
        XCTAssertEqual(row.target, "example.test:443")
        XCTAssertEqual(row.scheme, .connect)
        XCTAssertEqual(row.chosenUpstream, "second:8080")
        XCTAssertEqual(row.authMethod, "Negotiate")
        XCTAssertEqual(row.bytesSent, 4096)
        XCTAssertEqual(row.bytesReceived, 16384)
        XCTAssertEqual(row.durationMS, 5000, "include idle time after the last activity through settlement (#434)")
        XCTAssertEqual(row.outcome, .success)
    }

    func testFailedRetryKeepsItsOwnRouteAndFirstTerminalResult() throws {
        let sink = RecordingConnectionAuditSink()
        let completions = NIOLockedValueBox<[RequestOutcome]>([])
        let exchange = ProxyExchange(
            scheme: .http, clientAddress: "127.0.0.1", sink: sink, onClosed: { _ in },
            onCompleted: { result, _ in completions.withLockedValue { $0.append(result) } }
        )
        let info = ActiveConnectionInfo(
            id: exchange.id, destination: "https://example.test:8443/path?private", upstream: "guess:8080", method: "GET"
        )
        exchange.open(info, pac: .noOpinion, bypass: false, https: true)
        exchange.select("first:8080", authMethod: "NTLM")
        exchange.select("last:8080")
        exchange.finish(.failed(.upstream))
        exchange.finish(.succeeded)
        XCTAssertEqual(completions.withLockedValue { $0 }, [.failed(.upstream)])
        XCTAssertEqual(sink.records().count, 1)
        let row = try XCTUnwrap(sink.records().first)
        XCTAssertEqual(row.outcome, .failure(reason: "upstream"))
        XCTAssertEqual(row.chosenUpstream, "last:8080")
        XCTAssertNil(row.authMethod, "retrying a new endpoint must clear the previous mechanism (#434)")
        XCTAssertEqual(row.scheme, .https)
        XCTAssertEqual(row.target, "https://example.test:8443/path?<redacted>")
    }

    func testCancelledUploadNeverClosesAnUnopenedDisplayRow() throws {
        let sink = RecordingConnectionAuditSink()
        let exchange = ProxyExchange(
            scheme: .http, clientAddress: nil, sink: sink,
            onClosed: { _ in XCTFail("a partial upload never entered the active list (#434)") }
        )
        exchange.sent(7)
        exchange.finish(.failed(.client))
        exchange.finish(.failed(.local))
        XCTAssertEqual(sink.records().map(\.outcome), [.failure(reason: "client")])
        let row = try XCTUnwrap(sink.records().first)
        XCTAssertNil(row.chosenUpstream)
        XCTAssertEqual(row.bytesSent, 7)
        XCTAssertEqual(row.target, "<unparsed>")
    }

    func testDisabledAuditStillSettlesTheActiveRowAndMetrics() {
        let closed = NIOLockedValueBox<[UUID]>([])
        let outcomes = NIOLockedValueBox<[RequestOutcome]>([])
        let exchange = ProxyExchange(
            scheme: .http, clientAddress: nil, sink: nil,
            onClosed: { id in closed.withLockedValue { $0.append(id) } },
            onCompleted: { result, _ in outcomes.withLockedValue { $0.append(result) } }
        )
        XCTAssertFalse(exchange.auditing)
        exchange.open(ActiveConnectionInfo(id: exchange.id, destination: "/", upstream: "DIRECT", method: "GET"),
                      pac: .noOpinion, bypass: true)
        exchange.finish(.failed(.origin))
        exchange.finish(.succeeded)
        XCTAssertEqual(closed.withLockedValue { $0 }, [exchange.id])
        XCTAssertEqual(outcomes.withLockedValue { $0 }, [.failed(.origin)])
    }
}
