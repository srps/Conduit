// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import PlatformMac
import ProxyAuth
import ProxyKernel

enum KerberosWorkerScenarios {
    /// This executable can only answer with synthetic data. The simulator
    /// exercises the real signed re-exec, both sockets and process retirement
    /// without asking GSS for a credential or opening a network connection.
    static func worker(arguments: [String]) -> Int32? {
        let server = KerberosHandshakeWorker(make: { Fixture() })
        return SystemKerberosWorker.run(arguments: arguments, handle: server.handle)
    }

    private final class Fixture: GSSTokenProvider, @unchecked Sendable {
        private var peer: String?
        private let marker = withUnsafeBytes(of: getpid()) { Data($0) }

        func generateToken(host: String, inputToken: Data?) throws -> Data? {
            if let inputToken {
                guard peer == host, inputToken == marker else { throw KerberosAuthError.emptyToken }
            } else {
                peer = host
            }
            return marker
        }

        func verifyAcceptor(host: String, token: Data) throws {
            guard peer == host, token == marker else { throw ProxyIdentityRejected.malformed }
        }

        func resetContext() { peer = nil }
    }

    static func rotation() async throws -> ScenarioResult {
        let start = Date()
        let events = RuntimeEventLog(capacity: 12)
        let pool = KerberosWorkerPool(launcher: SystemKerberosWorker(), maximumStarts: 2, eventSink: { events.append($0) })
        let host = "kerberos-worker.example"
        let old = pool.makeContext()
        let other = pool.makeContext()
        let fresh = pool.makeContext()
        let wrong = pool.makeContext()

        func begin(_ context: any GSSTokenProvider) throws -> Data {
            guard let token = try context.generateToken(host: host, inputToken: nil),
                  token.count == MemoryLayout<pid_t>.size else { throw KerberosWorkerFailure.framing }
            return token
        }

        let first = try begin(old)
        let second = try begin(other)
        try other.verifyAcceptor(host: host, token: second)
        let third = try begin(fresh)
        let continuation = try old.generateToken(host: host, inputToken: first)
        try old.verifyAcceptor(host: host, token: first)
        let retired = first.withUnsafeBytes { $0.loadUnaligned(as: pid_t.self) }
        for _ in 0..<200 {
            if getpgid(retired) < 0 && errno == ESRCH { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let exited = getpgid(retired) < 0 && errno == ESRCH
        try fresh.verifyAcceptor(host: host, token: third)
        _ = try begin(wrong)
        var refused = false
        do {
            try wrong.verifyAcceptor(host: host, token: first)
        } catch is ProxyIdentityRejected {
            refused = true
        }
        let parent = withUnsafeBytes(of: getpid()) { Data($0) }
        let starts = events.events.filter { $0.event == "auth.kerberos_worker_started" }
        return ScenarioResult(
            name: "kerberos-worker-rotation", clientCount: 4, clientsOpened: 4, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(start),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("FB26136647: both handshakes shared a child process", first == second && first != parent),
                .init("FB26136647: the next handshake used a different child at the limit", first != third && third != parent),
                .init("the outstanding challenge and proof stayed with their original context", continuation == first),
                .init("the retired process exited after its last proof, releasing Heimdal's allocations", exited),
                .init("a proof from the wrong worker was rejected before opening a tunnel (0066)", refused),
                .init("two starts and the rotation are observable without token bytes",
                      starts.count == 2 && starts.last?.detail?.contains("reason=rotation") == true && events.events.count == 2)
            ],
            notes: ["Synthetic GSS over two real child processes. No sign-in or proxy connection."]
        )
    }
}
