// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import PlatformMac
import XCTest
@testable import ProxyAuth
@testable import ProxyKernel

/// FB26136647. These tests run both sides of the production worker protocol
/// over in-memory channels. The simulator also exercises actual child processes.
final class KerberosWorkerTests: XCTestCase {
    private let host = "worker.sim.example"
    private static let output = Data([0x60, 0x03, 0x06, 0x01])

    private final class Fixture: GSSTokenProvider {
        let start: @Sendable (String, Data?) throws -> Data?
        let reset: @Sendable () -> Void
        init(start: @escaping @Sendable (String, Data?) throws -> Data? = { _, _ in KerberosWorkerTests.output },
             reset: @escaping @Sendable () -> Void = {}) {
            self.start = start
            self.reset = reset
        }
        func generateToken(host: String, inputToken: Data?) throws -> Data? { try start(host, inputToken) }
        func verifyAcceptor(host: String, token: Data) throws {
            guard token == KerberosWorkerTests.output else { throw ProxyIdentityRejected.malformed }
        }
        func resetContext() { reset() }
    }

    private struct Recovery: KerberosTicketRecovering {
        let primes: NIOLockedValueBox<Int>
        func primeServiceTicket(host: String) throws { primes.withLockedValue { $0 += 1 } }
    }

    private func provider(
        launcher: any KerberosWorkerLaunching, events: RuntimeEventLog,
        mode: AuthenticationMode = .systemNegotiated, recovery: (any KerberosTicketRecovering)? = nil,
        target: String = "fixture.kerberos.example"
    ) throws -> any ProxyAuthenticator {
        var config = ProxyConfig.testFixture()
        let upstream = UpstreamProxy(name: "synthetic", host: target, port: 3128, priority: 0)
        config.upstreams = [upstream]
        config.authMode = mode
        let frozen = config
        let creds = ProxyCredentials(username: "fixture", domain: "TEST", workstation: "TEST",
                                     ntHash: .repeating(0x11, count: 16))
        let store = InMemoryCredentialProvider(initialCredentials: [upstream: creds])
        let make = credentialBasedAuthenticatorProvider(
            configProvider: { frozen }, credentialProvider: store, kerberosTicketRecovery: recovery,
            kerberosWorker: launcher, eventSink: { events.append($0) })
        return try make(upstream)
    }

    func testWorkerStartsOnlyWhenNegotiatingAndTransportFailureCannotDowngradeToSavedNTLM() throws {
        let calls = NIOLockedValueBox(0)
        let events = RuntimeEventLog()
        let launcher = FakeKerberosWorkerLauncher {
            calls.withLockedValue { $0 += 1 }
            throw KerberosWorkerFailure.launch
        }
        _ = try provider(launcher: launcher, events: events, mode: .none)
        _ = try provider(launcher: launcher, events: events, mode: .ntlmv2).initialToken(for: host)
        let auth = try provider(launcher: launcher, events: events)
        XCTAssertEqual(calls.withLockedValue { $0 }, 0, "Start a worker lazily so other authentication modes stay independent of FB26136647.")
        XCTAssertThrowsError(try auth.initialToken(for: "launch-failure.sim.example")) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .launch, "Losing the worker is not credential absence. Do not retry with NTLM.")
        }
        XCTAssertEqual(calls.withLockedValue { $0 }, 1)
        XCTAssertEqual(events.events.map(\.event), ["auth.kerberos_worker_failed"])
        XCTAssertTrue(events.events.first?.detail?.contains("reason=launch") == true)
    }

    func testCredentialAbsenceAndKDCProbeClassificationSurviveTransport() throws {
        let missing = FakeKerberosWorkerLauncher {
            let worker = KerberosHandshakeWorker(make: { Fixture { _, _ in throw KerberosAuthError.noTicket } })
            return FakeKerberosWorkerChannel(reply: worker.handle)
        }
        let noTicket = try provider(launcher: missing, events: RuntimeEventLog())
        XCTAssertTrue(try noTicket.initialToken(for: "no-ticket.sim.example").hasPrefix("NTLM "),
                      "Carry genuine no-ticket failures back to the existing fallback policy.")
        let events = RuntimeEventLog()
        let primes = NIOLockedValueBox(0)
        let recovery = FakeKerberosWorkerLauncher {
            let worker = KerberosHandshakeWorker(probe: { _ in
                .status(major: 851968, minor: UInt32(bitPattern: -1_765_328_228))
            }) {
                Fixture { host, _ in
                    guard primes.withLockedValue({ $0 }) > 0 else {
                        throw KerberosAuthError.serviceTicketUnavailable(host: host, major: 65536, minor: 0)
                    }
                    return KerberosWorkerTests.output
                }
            }
            return FakeKerberosWorkerChannel(reply: worker.handle)
        }
        let auth = try provider(launcher: recovery, events: events, recovery: Recovery(primes: primes))
        XCTAssertTrue(try auth.initialToken(for: "kdc-retry.sim.example").hasPrefix("Negotiate "))
        XCTAssertEqual(primes.withLockedValue { $0 }, 1, "The parent must still prime and retry once for confirmed KDC failure (#99).")
        XCTAssertEqual(events.events.map(\.event), [
            "auth.kerberos_worker_started", "auth.kerberos_recovery_started", "auth.kerberos_recovery_succeeded"
        ])
    }

    func testWorkerRotationPreservesTheParentsDiagnosticBudget() throws {
        let target = "probe-rotation.sim.example"
        let probes = NIOLockedValueBox(0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            let worker = KerberosHandshakeWorker(probe: { host in
                XCTAssertEqual(host, target, "Probe only the service name of the failed handshake (#99).")
                probes.withLockedValue { $0 += 1 }
                return .status(major: 851968, minor: UInt32(bitPattern: -1_765_328_228))
            }) {
                Fixture { host, _ in
                    throw KerberosAuthError.serviceTicketUnavailable(host: host, major: 65536, minor: 0)
                }
            }
            return FakeKerberosWorkerChannel(reply: worker.handle)
        }, maximumStarts: 1)
        for generation in 1...2 {
            XCTAssertThrowsError(try pool.makeContext().generateToken(host: target, inputToken: nil)) {
                let error = $0 as? KerberosAuthError
                XCTAssertEqual(error?.isKDCUnreachable, generation == 1,
                               "Only a fresh raw-mechanism probe can trigger ticket recovery (#99).")
                XCTAssertEqual(error?.diagnosticDetail?.contains("krb5_probe=cached"), generation == 2,
                               "Keep the last diagnostic across worker rotation without sending another TGS request.")
            }
        }
        XCTAssertEqual(probes.withLockedValue { $0 }, 1,
                       "The per-host probe budget belongs to the runtime and must outlive a worker (0083).")
    }

    func testFailedAttemptsCountAndOldContextsDrainBeforeAThirdWorkerCanStart() throws {
        let starts = NIOLockedValueBox(0)
        let closes = NIOLockedValueBox(0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            starts.withLockedValue { $0 += 1 }
            let worker = KerberosHandshakeWorker {
                Fixture { host, _ in
                    if host == "fail.example" { throw KerberosAuthError.noTicket }
                    return KerberosWorkerTests.output
                }
            }
            return FakeKerberosWorkerChannel(onClose: { closes.withLockedValue { $0 += 1 } }, reply: worker.handle)
        }, maximumStarts: 2)
        let old = pool.makeContext()
        _ = try old.generateToken(host: host, inputToken: nil)
        XCTAssertThrowsError(try pool.makeContext().generateToken(host: "fail.example", inputToken: nil))
        let fresh = pool.makeContext()
        _ = try fresh.generateToken(host: host, inputToken: nil)
        XCTAssertEqual(starts.withLockedValue { $0 }, 2, "Charge failed starts too. Heimdal can leak before the handshake completes.")
        XCTAssertEqual(closes.withLockedValue { $0 }, 0, "Do not switch the old proxy proof to the fresh worker (0066).")
        XCTAssertThrowsError(try pool.makeContext().generateToken(host: "fail.example", inputToken: nil))
        XCTAssertThrowsError(try pool.makeContext().generateToken(host: host, inputToken: nil)) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .capacity, "Keep at most two live generations while an old proof is outstanding.")
        }
        XCTAssertEqual(starts.withLockedValue { $0 }, 2)
        _ = try old.generateToken(host: host, inputToken: Data([1]))
        try old.verifyAcceptor(host: host, token: Self.output)
        XCTAssertEqual(closes.withLockedValue { $0 }, 1, "Reap the old worker on its final proof, even while the authenticator is retained.")
        let third = pool.makeContext()
        _ = try third.generateToken(host: host, inputToken: nil)
        XCTAssertEqual(starts.withLockedValue { $0 }, 3)
        try fresh.verifyAcceptor(host: host, token: Self.output)
        try third.verifyAcceptor(host: host, token: Self.output)
    }

    func testLostWorkerNeverReplaysTheChallengeOrAcceptsAnUnverifiedReply() throws {
        let starts = NIOLockedValueBox(0)
        let events = RuntimeEventLog()
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            let number = starts.withLockedValue { $0 += 1; return $0 }
            let server = KerberosHandshakeWorker(make: { Fixture() })
            return FakeKerberosWorkerChannel { request, lane in
                if number == 1, lane == .finish { throw KerberosWorkerFailure.disconnected }
                return try server.handle(request, on: lane)
            }
        }, eventSink: { events.append($0) })
        let gate = GSSInitiatorGate(cooldown: 5)
        let first = SystemGSSTokenProvider(gate: gate, workerContext: pool.makeContext())
        let second = SystemGSSTokenProvider(gate: gate, workerContext: pool.makeContext())
        _ = try first.generateToken(host: host, inputToken: nil)
        _ = try second.generateToken(host: host, inputToken: nil)
        XCTAssertThrowsError(try first.verifyAcceptor(host: host, token: Self.output)) {
            XCTAssertEqual(($0 as? ProxyIdentityRejected)?.detail, "worker_disconnected", "Loss of a worker must fail a pending proof closed (0066).")
        }
        XCTAssertThrowsError(try second.generateToken(host: host, inputToken: Data("sensitive-challenge".utf8)))
        XCTAssertEqual(starts.withLockedValue { $0 }, 1, "A continuation must never be replayed into a new GSS context.")
        _ = try second.generateToken(host: host, inputToken: nil)
        try second.verifyAcceptor(host: host, token: Self.output)
        XCTAssertEqual(starts.withLockedValue { $0 }, 2, "The next fresh handshake must replace a failed child.")
        XCTAssertEqual(events.events.map(\.event), [
            "auth.kerberos_worker_started", "auth.kerberos_worker_failed", "auth.kerberos_worker_started"
        ], "Worker failures from a single outage must be rate-limited per host and cause.")
        XCTAssertFalse(events.events.contains { $0.detail?.contains("sensitive-challenge") == true })
    }

    func testOutstandingContextLimitRecoversAsSoonAsAProofCompletes() throws {
        let launches = NIOLockedValueBox(0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            launches.withLockedValue { $0 += 1 }
            let server = KerberosHandshakeWorker(make: { Fixture() })
            return FakeKerberosWorkerChannel(reply: server.handle)
        })
        let gate = GSSInitiatorGate(cooldown: 5)
        let sessions = (0...HandshakeWire.maximumContexts).map { _ in
            SystemGSSTokenProvider(gate: gate, workerContext: pool.makeContext())
        }
        for session in sessions.dropLast() { _ = try session.generateToken(host: host, inputToken: nil) }
        let extra = try XCTUnwrap(sessions.last)
        XCTAssertThrowsError(try extra.generateToken(host: host, inputToken: nil)) {
            XCTAssertEqual($0 as? KerberosWorkerFailure, .capacity,
                           "Bound outstanding contexts in the FB26136647 worker, including discards waiting for the proof lane.")
        }
        try sessions[0].verifyAcceptor(host: host, token: Self.output)
        _ = try extra.generateToken(host: host, inputToken: nil)
        for session in sessions.dropFirst() { try session.verifyAcceptor(host: host, token: Self.output) }
        XCTAssertEqual(launches.withLockedValue { $0 }, 1,
                       "A local capacity limit must neither start a new process nor block a healthy proxy behind a KDC cooldown.")
    }

    func testResetAndBareChallengeReleaseOnlyTheirOwnContextOffTheCallingThread() throws {
        let began = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let resets = NIOLockedValueBox(0)
        let didReset = DispatchSemaphore(value: 0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            let server = KerberosHandshakeWorker {
                Fixture(reset: {
                    resets.withLockedValue { $0 += 1 }
                    didReset.signal()
                })
            }
            return FakeKerberosWorkerChannel { frame, lane in
                if lane == .finish {
                    began.signal()
                    guard release.wait(timeout: .now() + 3) == .success else { throw KerberosWorkerFailure.timeout }
                }
                return try server.handle(frame, on: lane)
            }
        })
        let auth = pool.makeContext()
        _ = try auth.generateToken(host: host, inputToken: nil)
        _ = try auth.generateToken(host: host, inputToken: Data())
        XCTAssertEqual(began.wait(timeout: .now() + 2), .success)
        auth.resetContext()
        auth.resetContext()
        release.signal()
        release.signal()
        for _ in 0..<2 {
            XCTAssertEqual(didReset.wait(timeout: .now() + 2), .success,
                           "A bare challenge and cancellation must both discard context state, without blocking a NIO event loop.")
        }
        XCTAssertEqual(resets.withLockedValue { $0 }, 2)
        XCTAssertThrowsError(try auth.verifyAcceptor(host: host, token: Self.output))
    }

    func testProofLaneRunsDuringAnUnrelatedTicketLookup() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let pool = KerberosWorkerPool(launcher: FakeKerberosWorkerLauncher {
            let server = KerberosHandshakeWorker {
                Fixture { host, _ in
                    if host == "busy.example" {
                        entered.signal()
                        guard release.wait(timeout: .now() + 3) == .success else { throw KerberosWorkerFailure.timeout }
                    }
                    return KerberosWorkerTests.output
                }
            }
            return FakeKerberosWorkerChannel(reply: server.handle)
        })
        let pending = pool.makeContext()
        _ = try pending.generateToken(host: host, inputToken: nil)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do { _ = try pool.makeContext().generateToken(host: "busy.example", inputToken: nil) }
            catch { XCTFail("Ticket lookup stopped before the proof could run. Keep the two worker lanes independent (0066).") }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        try pending.verifyAcceptor(host: host, token: Self.output)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
    }
}
