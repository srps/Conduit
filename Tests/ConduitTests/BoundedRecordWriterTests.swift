// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import XCTest
import ConduitShared
@testable import ProxyKernel

final class BoundedRecordWriterTests: XCTestCase {
    func testBlockedStorageBoundsInflightRecordsBytesAndFlush() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let output = NIOLockedValueBox<[Data]>([])
        var limits = RecordWriterLimits()
        limits.maxPendingRecords = 3
        limits.maxPendingBytes = 12
        limits.maxBatchRecords = 2
        limits.maxBatchBytes = 8
        let writer = BoundedRecordWriter(limits: limits, write: { batch in
            started.signal()
            release.wait()
            output.withLockedValue { $0.append(contentsOf: batch) }
        }, reportFailure: { _ in XCTFail("Unexpected storage failure") })
        writer.append(Data("0000".utf8))
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        defer { for _ in 0..<4 { release.signal() }; writer.flush() }
        writer.append(Data("1111".utf8))
        writer.append(Data("2222".utf8))
        // A blocked write still counts against capacity; sustained production
        // cannot accumulate an unbounded Dispatch queue or captured payloads.
        for _ in 0..<10_000 { writer.append(Data("3333".utf8)) }
        XCTAssertEqual(writer.statistics.pendingRecords, 3)
        XCTAssertEqual(writer.statistics.pendingBytes, 12)
        XCTAssertEqual(writer.statistics.droppedRecords, 10_000)
        let before = DispatchTime.now().uptimeNanoseconds
        XCTAssertFalse(writer.flush(timeout: 0.01))
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - before, 500_000_000)
        XCTAssertEqual(writer.statistics.flushTimeouts, 1)
        release.signal()
        release.signal()
        XCTAssertTrue(writer.flush())
        XCTAssertEqual(writer.statistics.pendingRecords, 0)
        XCTAssertEqual(writer.statistics.pendingBytes, 0)
        XCTAssertEqual(writer.statistics.writtenRecords, 3)
        XCTAssertEqual(output.withLockedValue { $0.map { String(decoding: $0, as: UTF8.self) } },
                       ["0000", "1111", "2222"])
    }

    func testByteLimitAndOversizedBatchRecordAreIndependentOfRecordLimit() {
        var limits = RecordWriterLimits()
        limits.maxPendingRecords = 100
        limits.maxPendingBytes = 4
        limits.maxBatchBytes = 8
        let writer = BoundedRecordWriter(limits: limits, write: { _ in XCTFail("Oversized record written") },
                                         reportFailure: { _ in })
        XCTAssertFalse(writer.append(Data(repeating: 1, count: 5)), "the caller learns that its record was dropped")
        XCTAssertFalse(writer.append(Data(repeating: 1, count: 9)))
        XCTAssertTrue(writer.flush())
        XCTAssertEqual(writer.statistics.droppedRecords, 2)
        XCTAssertEqual(writer.statistics.pendingBytes, 0)
    }

    func testFailureIsCountedReportedAndCapacityRecovers() {
        let errors = NIOLockedValueBox<[String]>([])
        let writer = BoundedRecordWriter(write: { _ in throw CocoaError(.fileWriteNoPermission) },
                                         reportFailure: { error in errors.withLockedValue { $0.append(error) } })
        writer.append(Data("record\n".utf8))
        XCTAssertTrue(writer.flush())
        XCTAssertEqual(writer.statistics.failedRecords, 1)
        XCTAssertEqual(writer.statistics.pendingBytes, 0)
        XCTAssertEqual(errors.withLockedValue { $0.count }, 1)
        writer.append(Data("retry\n".utf8))
        XCTAssertTrue(writer.flush())
        XCTAssertEqual(writer.statistics.failedRecords, 2)
    }

    func testFileAppendPreservesExistingRecordsAndRotatesWholeGenerations() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.ndjson")
        let file = RotatingRecordFile(fileURL: url, maxBytes: 12, retention: .currentOnly, destinationGuard: UncheckedRecordFileDestination())
        try file.append([Data("one\n".utf8), Data("two\n".utf8)])
        try file.append([Data("tri\n".utf8)])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "one\ntwo\ntri\n")
        try file.append([Data("four\n".utf8), Data("five\n".utf8)])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "four\nfive\n")
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, 12)
    }

    /// #329. A rotation of `events.ndjson` keeps the generation it ends as `events.ndjson.1`, so the records just
    /// before the cap stay readable; each file stays within the cap.
    func testEventsRotationKeepsTheGenerationItEnds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.ndjson")
        let previous = directory.appendingPathComponent("events.ndjson.1")
        let maxBytes = 1_024
        let writer = RuntimeEventFileWriter(fileURL: url, maxBytes: maxBytes, logger: DiscardingLogSink(),
                                            destinationGuard: UncheckedRecordFileDestination(), eventLog: RuntimeEventLog(capacity: 4))
        let names = (0..<40).map { "fixture.\($0)" }
        for name in names {
            writer.record(RuntimeEvent(kind: .health, event: name))
            XCTAssertTrue(writer.flush())
        }

        let current = try Self.eventNames(in: url)
        XCTAssertFalse(current.isEmpty)
        let kept = try Self.eventNames(in: previous)
        XCTAssertFalse(kept.isEmpty, "the rotation left only the events after it")
        XCTAssertEqual(kept + current, Array(names.suffix(kept.count + current.count)),
                       "the two generations are the newest events, in order, with none missing between them")
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, maxBytes)
        XCTAssertLessThanOrEqual(try Data(contentsOf: previous).count, maxBytes)
    }

    /// Each rotation replaces the one kept generation, so the disk bound is two files of `maxBytes`.
    func testPreviousGenerationRetentionKeepsOneGeneration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.ndjson")
        let previous = RotatingRecordFile.previousGenerationURL(of: url)
        let file = RotatingRecordFile(fileURL: url, maxBytes: 12, retention: .previousGeneration,
                                      destinationGuard: UncheckedRecordFileDestination())
        try file.append([Data("one\n".utf8), Data("two\n".utf8), Data("tri\n".utf8), Data("four\n".utf8)])
        XCTAssertEqual(try String(contentsOf: previous, encoding: .utf8), "one\ntwo\ntri\n")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "four\n")
        try file.append([Data("five\n".utf8), Data("six\n".utf8)])
        XCTAssertEqual(try String(contentsOf: previous, encoding: .utf8), "four\nfive\n")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "six\n")
        XCTAssertEqual(file.rotationCount, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["events.ndjson", "events.ndjson.1"])
    }

    /// `pmctl` cannot import the kernel, so it names the previous generation itself; both names must agree.
    func testReadersNameThePreviousGenerationTheWriterRotatesTo() {
        let environment = RuntimeEnvironment(configDirectory: URL(fileURLWithPath: "/state", isDirectory: true))
        XCTAssertEqual(environment.eventsFile.lastPathComponent, ControlEventLog.fileName)
        XCTAssertEqual(environment.previousEventsFile.lastPathComponent, ControlEventLog.previousFileName)
        XCTAssertEqual(environment.previousEventsFile, ControlEventLog.previousGeneration(of: environment.eventsFile))
    }

    private static func eventNames(in url: URL) throws -> [String] {
        try Data(contentsOf: url).split(separator: 0x0A).map { try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0)).event }
    }

    func testFileRetiresTornTailBeforeAppending() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("events.ndjson")
        try Data("{\"ok\":true}\n{\"torn\":".utf8).write(to: url)
        let file = RotatingRecordFile(fileURL: url, maxBytes: 128, retention: .currentOnly, destinationGuard: UncheckedRecordFileDestination())
        try file.append([Data("{\"new\":true}\n".utf8)])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{\"new\":true}\n")
        XCTAssertEqual(file.rotationCount, 1)
    }

    /// The exit's diagnostic flush, the one the host and pm-proxy run, drains an audit record accepted before it into the file whole.
    func testTheExitFlushDrainsAlreadyAcceptedAuditRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("audit.ndjson")
        let events = RuntimeEventLog(capacity: 8)
        let sink = FileConnectionAuditSink(fileURL: url, logger: DiscardingLogSink(),
                                           destinationGuard: UncheckedRecordFileDestination(), eventLog: events)
        let eventsWriter = RuntimeEventFileWriter(fileURL: directory.appendingPathComponent("events.ndjson"), logger: DiscardingLogSink(),
                                                  destinationGuard: UncheckedRecordFileDestination(), eventLog: events)
        let record = ConnectionAuditRecord(id: UUID(), timestamp: Date(), clientAddress: "127.0.0.1",
            scheme: .https, target: "fixture.test:443", pacDecision: nil, chosenUpstream: "DIRECT",
            authMethod: nil, bytesSent: 1, bytesReceived: 1, durationMS: 1, outcome: .success)
        sink.record(record)
        let report = await DiagnosticFlush.run(
            phase: DiagnosticFlushPhase(), audit: sink, events: eventsWriter,
            snapshot: makeSnapshotArtifactWriter(fileURL: directory.appendingPathComponent("snapshot.json"),
                                                 logger: DiscardingLogSink(),
                                                 destinationGuard: UncheckedRecordFileDestination(), eventLog: events),
            eventLog: events, logger: DiscardingLogSink())
        XCTAssertEqual(report.audit, .drained)
        XCTAssertEqual(sink.statistics.pendingRecords, 0)
        let line = try Data(contentsOf: url).split(separator: 0x0A).first!
        let decoded = try CanonicalJSON.decoder().decode(ConnectionAuditRecord.self, from: Data(line))
        XCTAssertEqual(decoded.id, record.id)
        XCTAssertEqual(decoded.target, record.target)
        XCTAssertEqual(decoded.outcome, record.outcome)
        XCTAssertEqual(decoded.timestamp.timeIntervalSince1970, record.timestamp.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testRecordingAuditSinkBoundsAndRecoversAfterClear() {
        let sink = RecordingConnectionAuditSink(capacity: 1)
        let record = ConnectionAuditRecord(id: UUID(), timestamp: Date(), clientAddress: nil,
            scheme: .https, target: "fixture.test:443", pacDecision: nil, chosenUpstream: "DIRECT",
            authMethod: nil, bytesSent: 0, bytesReceived: 0, durationMS: 0, outcome: .success)
        sink.record(record)
        sink.record(record)
        XCTAssertEqual(sink.records().count, 1)
        XCTAssertEqual(sink.statistics.droppedRecords, 1)
        sink.clear()
        XCTAssertEqual(sink.statistics.pendingBytes, 0)
        sink.record(record)
        XCTAssertEqual(sink.records().count, 1)
    }

    /// Audit that cannot drain asynchronously. The shared phase must report it as unavailable, not drained.
    private struct UndrainableAuditSink: ConnectionAuditSink {
        func record(_ record: ConnectionAuditRecord) {}
        @discardableResult func flush(timeout: TimeInterval) -> Bool { false }
    }

    func testShutdownPersistsAuditTimeoutBeforeReturning() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("events.ndjson")
        let events = RuntimeEventLog(capacity: 8)
        let writer = RuntimeEventFileWriter(fileURL: url, logger: DiscardingLogSink(),
                                            destinationGuard: UncheckedRecordFileDestination(), eventLog: events)
        events.setSink { writer.record($0) }
        let report = await DiagnosticFlush.run(
            phase: DiagnosticFlushPhase(), audit: UndrainableAuditSink(), events: writer,
            snapshot: makeSnapshotArtifactWriter(fileURL: directory.appendingPathComponent("snapshot.json"),
                                                 logger: DiscardingLogSink(),
                                                 destinationGuard: UncheckedRecordFileDestination(), eventLog: events),
            eventLog: events, logger: DiscardingLogSink())
        XCTAssertEqual(report.audit, .unavailable)
        XCTAssertEqual(report.events, .drained)
        XCTAssertFalse(report.allConfirmed)
        XCTAssertTrue(writer.flush(timeout: 2))
        let rows = try Data(contentsOf: url).split(separator: 0x0A).map {
            try CanonicalJSON.decoder().decode(RuntimeEvent.self, from: Data($0))
        }
        XCTAssertEqual(rows.first?.event, "observability.flush_timeout")
        XCTAssertEqual(rows.first?.detail, "auditFlushed=false eventsFlushed=true audit=unavailable events=drained")
        XCTAssertEqual(writer.statistics.pendingRecords, 0)
    }

    func testRecordingLogSinkDropsAtCapacityAndReportsLoss() {
        let sink = RecordingLogSink(capacity: 2)
        for i in 0..<3 { sink.log(.warning, "entry-\(i)", category: .general) }
        XCTAssertEqual(sink.entries().count, 2)
        XCTAssertEqual(sink.droppedRecords, 1)
        sink.clear()
        sink.log(.warning, "after-clear", category: .general)
        XCTAssertEqual(sink.entries().count, 1)
    }
}
