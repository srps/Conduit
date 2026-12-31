// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel

/// Only these messages go over the two inherited sockets. No command line,
/// file, control client or event carries the opaque tokens. The real context
/// (including its keys) never leaves the worker.
enum HandshakeWire {
    static let maximumStarts = 4_096
    static let maximumContexts = 1_024
    static let maximumTokenBytes = 128 * 1_024

    enum Operation: Codable {
        case begin(String)
        case challenge(Data)
        case probe
        case verify(Data)
        case discard

        var lane: KerberosWorkerLane {
            switch self {
            case .begin, .challenge, .probe: .initiate
            case .verify, .discard: .finish
            }
        }
    }

    struct Request: Codable {
        let id: UInt32
        let operation: Operation
    }

    enum Result: Codable {
        case token(Data?)
        case diagnosis(KerberosMechStatus)
        case finished
        case rejected(ProxyIdentityRejected)
        case kerberos(KerberosAuthError)
        case failure(KerberosWorkerFailure)
    }

    struct Reply: Codable {
        let id: UInt32
        let result: Result
    }

    static func pack(_ message: some Encodable) throws -> SecretBytes {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var data = try encoder.encode(message)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        guard data.count <= KerberosWorkerLane.maximumFrameBytes else { throw KerberosWorkerFailure.framing }
        return SecretBytes(data)
    }

    static func unpack<T: Decodable>(_ type: T.Type, _ frame: SecretBytes) throws -> T {
        guard frame.count <= KerberosWorkerLane.maximumFrameBytes else { throw KerberosWorkerFailure.framing }
        return try frame.withUnsafeBytes { bytes in
            var data = Data(buffer: bytes)
            defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
            return try PropertyListDecoder().decode(type, from: data)
        }
    }
}

/// One per child process. Initiation and verification can overlap on different
/// contexts. Take the context out while operating on it, never hold the table
/// lock across a GSS call, and never reconstruct a lost context for a reply.
package final class KerberosHandshakeWorker: @unchecked Sendable {
    private struct Session {
        let host: String
        let provider: any GSSTokenProvider
    }

    private let lock = NSLock()
    private var sessions: [UInt32: Session] = [:]
    private var lastID: UInt32 = 0
    private var pendingProbe: (id: UInt32, host: String)?
    private let make: @Sendable () -> any GSSTokenProvider
    private let probe: @Sendable (String) -> KerberosMechStatus

    /// The caller's gate covers all generations and the recovery retry. A
    /// second cooldown here would suppress the retry after successful priming.
    package convenience init() {
        let gate = GSSInitiatorGate(cooldown: 0)
        self.init(probe: SystemGSSTokenProvider.probeKerberosMech(host:)) {
            SystemGSSTokenProvider(gate: gate, mechDiagnoser: nil)
        }
    }

    package init(
        probe: @escaping @Sendable (String) -> KerberosMechStatus = { _ in .probeFailed },
        make: @escaping @Sendable () -> any GSSTokenProvider
    ) {
        self.probe = probe
        self.make = make
    }

    package func handle(_ frame: SecretBytes, on lane: KerberosWorkerLane) throws -> SecretBytes {
        let request = try HandshakeWire.unpack(HandshakeWire.Request.self, frame)
        guard request.operation.lane == lane, request.id > 0, request.id <= HandshakeWire.maximumStarts else {
            throw KerberosWorkerFailure.framing
        }
        let result: HandshakeWire.Result
        do {
            result = try perform(request.operation, id: request.id)
        } catch let error as KerberosAuthError {
            result = .kerberos(error)
        } catch let error as ProxyIdentityRejected {
            result = .rejected(error)
        } catch let error as KerberosWorkerFailure {
            result = .failure(error)
        } catch {
            // No arbitrary error descriptions in replies or diagnostics.
            result = .failure(.provider)
        }
        return try HandshakeWire.pack(HandshakeWire.Reply(id: request.id, result: result))
    }

    private func perform(_ operation: HandshakeWire.Operation, id: UInt32) throws -> HandshakeWire.Result {
        let session: Session
        let input: Data?
        switch operation {
        case .begin(let host):
            guard KerberosTicketRecoveryReply.isValidHost(host) else { throw KerberosWorkerFailure.framing }
            try lock.withLock {
                pendingProbe = nil
                guard id > lastID else { throw KerberosWorkerFailure.context }
                guard sessions.count < HandshakeWire.maximumContexts else { throw KerberosWorkerFailure.capacity }
                lastID = id
            }
            session = Session(host: host, provider: make())
            input = nil
        case .challenge(let token):
            lock.withLock { pendingProbe = nil }
            session = try take(id, token: token)
            input = token
        case .probe:
            // The serial initiation lane can follow a failed ticket request
            // with one diagnostic for exactly that service. It takes no SPN.
            let host = try lock.withLock {
                guard let pendingProbe, pendingProbe.id == id else { throw KerberosWorkerFailure.context }
                self.pendingProbe = nil
                return pendingProbe.host
            }
            return .diagnosis(probe(host))
        case .verify(let token):
            let pending = try take(id, token: token)
            defer { pending.provider.resetContext() }
            try pending.provider.verifyAcceptor(host: pending.host, token: token)
            return .finished
        case .discard:
            let pending = lock.withLock { sessions.removeValue(forKey: id) }
            pending?.provider.resetContext()
            return .finished
        }

        let output: Data?
        do {
            output = try session.provider.generateToken(host: session.host, inputToken: input)
        } catch let error as KerberosAuthError {
            if case .serviceTicketUnavailable(_, _, _, nil) = error {
                lock.withLock { pendingProbe = (id, session.host) }
            }
            throw error
        }
        guard (output?.count ?? 0) <= HandshakeWire.maximumTokenBytes else { throw KerberosWorkerFailure.framing }
        lock.withLock { sessions[id] = session }
        return .token(output)
    }

    private func take(_ id: UInt32, token: Data) throws -> Session {
        guard (1...HandshakeWire.maximumTokenBytes).contains(token.count),
              let session = lock.withLock({ sessions.removeValue(forKey: id) }) else {
            throw KerberosWorkerFailure.context
        }
        return session
    }
}
