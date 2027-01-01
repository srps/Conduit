// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import NIOConcurrencyHelpers
import XCTest
@testable import PlatformMac
@testable import ProxyAuth
@testable import ProxyKernel

final class KerberosWorkerTransportTests: XCTestCase {
    func testFrameLimitsAreAppliedBeforeReadingTheBody() throws {
        for size in [0, KerberosWorkerLane.maximumFrameBytes + 1, Int(UInt32.max)] {
            let (socket, peer) = try WorkerSocket.pair()
            try peer.write(contentsOf: withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) })
            XCTAssertThrowsError(try socket.read(deadline: .now() + .milliseconds(500))) {
                XCTAssertEqual($0 as? KerberosWorkerFailure, .framing,
                    "Reject an invalid worker length before waiting or allocating. The FB26136647 fix must bound its own storage.")
            }
        }
        let (socket, peer) = try WorkerSocket.pair()
        let frame = SecretBytes.repeating(0x55, count: KerberosWorkerLane.maximumFrameBytes + 1)
        XCTAssertThrowsError(try socket.write(frame, deadline: .now() + .seconds(1))) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .framing)
        }
        try peer.close()
    }

    func testPartialFrameAndBlockedWriteHaveDeadlinesAndCloseDoesNotSignalTheHost() throws {
        let (socket, peer) = try WorkerSocket.pair()
        // A regression in O_NONBLOCK must fail the deadline assertion, not
        // leave XCTest stuck inside send() on macOS indefinitely.
        let watchdog = DispatchWorkItem { socket.interrupt() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: watchdog)
        defer { watchdog.cancel() }
        try peer.write(contentsOf: Data([0, 0, 0, 10, 1]))
        XCTAssertThrowsError(try socket.read(deadline: .now() + .milliseconds(30))) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .timeout, "A stalled worker must not block the global Kerberos gate forever.")
        }
        let frame = SecretBytes.repeating(42, count: KerberosWorkerLane.maximumFrameBytes)
        XCTAssertThrowsError(try socket.write(frame, deadline: .now() + .milliseconds(30))) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .timeout, "The same deadline must bound a write to a worker that stopped reading.")
        }
        try peer.close()
        XCTAssertThrowsError(try socket.write(SecretBytes([1]), deadline: .now() + .seconds(1))) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .disconnected, "A worker exit must not take the proxy down with SIGPIPE.")
        }
    }

    func testLargeFrameRoundTripsUsingShortReadsAndWrites() throws {
        let (socket, other) = try WorkerSocket.pair()
        let peer = try WorkerSocket(other)
        let data = SecretBytes.repeating(23, count: KerberosWorkerLane.maximumFrameBytes)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            do {
                let frame = try peer.read(deadline: .now() + .seconds(3))
                try peer.write(frame, deadline: .now() + .seconds(3))
            } catch {
                XCTFail("FB26136647 worker round trip failed. Transfer the whole bounded frame before its deadline.")
            }
        }
        try socket.write(data, deadline: .now() + .seconds(3))
        XCTAssertEqual(try socket.read(deadline: .now() + .seconds(3)), data)
        XCTAssertEqual(done.wait(timeout: .now() + 3), .success)
    }

    func testWrongLaneAndStaleOrReplayedContextsAreRefusedBeforeGeneratingTokens() throws {
        let attempts = NIOLockedValueBox(0)
        let worker = KerberosHandshakeWorker {
            attempts.withLockedValue { $0 += 1 }
            return SystemGSSTokenProvider(gssAttempt: { _, _ in Data([1]) })
        }
        func request(_ id: UInt32, _ op: HandshakeWire.Operation) throws -> SecretBytes {
            try HandshakeWire.pack(HandshakeWire.Request(id: id, operation: op))
        }
        func reply(_ id: UInt32, _ op: HandshakeWire.Operation) throws -> HandshakeWire.Result {
            let raw = try worker.handle(request(id, op), on: op.lane)
            return try HandshakeWire.unpack(HandshakeWire.Reply.self, raw).result
        }
        let start = HandshakeWire.Operation.begin("proxy.example")
        XCTAssertThrowsError(try worker.handle(request(1, start), on: .finish))
        XCTAssertThrowsError(try worker.handle(request(0, start), on: .initiate))
        XCTAssertThrowsError(try worker.handle(request(UInt32.max, start), on: .initiate))
        guard case .failure(.framing) = try reply(1, .begin("bad\nhost")),
              case .failure(.context) = try reply(1, .probe),
              case .failure(.context) = try reply(2, .challenge(Data([1]))),
              case .token = try reply(1, start),
              case .failure(.context) = try reply(1, .probe),
              case .finished = try reply(1, .discard),
              case .failure(.context) = try reply(1, start),
              case .failure(.context) = try reply(1, .verify(Data([1]))) else {
            return XCTFail("The FB26136647 worker must reject malformed, lost and reused contexts before reaching GSS.")
        }
        XCTAssertEqual(attempts.withLockedValue { $0 }, 1)
    }

    func testCorruptOrMismatchedReplyRetiresTheChannelAndNeverAppearsInEvents() throws {
        let badReplies = [
            try HandshakeWire.pack(HandshakeWire.Reply(id: 8, result: .token(Data([1])))),
            try HandshakeWire.pack(HandshakeWire.Reply(id: 1, result: .finished)),
            try HandshakeWire.pack(HandshakeWire.Reply(id: 1, result: .token(Data(count: HandshakeWire.maximumTokenBytes + 1)))),
            try HandshakeWire.pack(HandshakeWire.Reply(id: 1, result: .kerberos(
                .serviceTicketUnavailable(host: "unexpected.example", major: 1, minor: 2)))),
            SecretBytes(utf8: "untrusted-frame-contents")
        ]
        for reply in badReplies {
            let events = RuntimeEventLog()
            let retired = NIOLockedValueBox(0)
            let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
                FakeKerberosWorkerChannel(onClose: { retired.withLockedValue { $0 += 1 } }) { _, _ in reply }
            }, eventSink: { events.append($0) })
            XCTAssertThrowsError(try pool.makeContext().generateToken(host: "proxy.test", inputToken: nil)) {
                XCTAssertEqual($0 as? KerberosWorkerFailure, .framing)
            }
            XCTAssertEqual(retired.withLockedValue { $0 }, 1)
            XCTAssertEqual(events.events.last?.detail, "host=proxy.test reason=framing suppressed=0",
                           "Do not propagate worker bytes or decoder diagnostics into authentication events.")
        }
    }

    func testInvalidHostAndOversizeProofNeverEnterTheWorkerOrDiagnostics() throws {
        let events = RuntimeEventLog()
        let launches = NIOLockedValueBox(0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            launches.withLockedValue { $0 += 1 }
            let worker = KerberosHandshakeWorker {
                SystemGSSTokenProvider(gssAttempt: { _, _ in Data([1]) })
            }
            return FakeKerberosWorkerChannel { frame, lane in
                let request = try HandshakeWire.unpack(HandshakeWire.Request.self, frame)
                if case .verify = request.operation {
                    XCTFail("An oversized proof must fail at the parent boundary before IPC (0083).")
                }
                return try worker.handle(frame, on: lane)
            }
        }, eventSink: { events.append($0) })
        let context = pool.makeContext()
        XCTAssertThrowsError(try context.generateToken(host: "bad\nuntrusted", inputToken: nil))
        XCTAssertEqual(launches.withLockedValue { $0 }, 0)
        XCTAssertEqual(events.events.first?.detail, "host=invalid reason=framing suppressed=0",
                       "Never echo an unvalidated host in an authentication event.")
        _ = try context.generateToken(host: "valid.example", inputToken: nil)
        let oversized = Data(count: HandshakeWire.maximumTokenBytes + 1)
        XCTAssertThrowsError(try context.verifyAcceptor(host: "valid.example", token: oversized)) {
            XCTAssertEqual(($0 as? ProxyIdentityRejected)?.detail, "malformed")
        }
        XCTAssertThrowsError(try context.verifyAcceptor(host: "valid.example", token: Data([1]))) {
            XCTAssertEqual(($0 as? ProxyIdentityRejected)?.detail, "no_context",
                           "A bad proof consumes the context and cannot be replaced with another one (0066).")
        }
    }
}
