// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The client side of the control socket (decision 0078). Each exchange opens its own connection and closes it after the reply. A
/// subscription keeps its connection until it is cancelled or ends.
package struct ControlSocketTransport: ControlRuntimeTransport {
    /// How long a refused connection is tried again.
    private static let refusalPatience: Duration = .seconds(2)
    private static let refusalInterval: Duration = .milliseconds(20)

    private let path: String

    package init(path: String) {
        self.path = path
    }

    package func exchange(_ request: Data, limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> Data {
        let connection = try await send(request, limits: limits, deadline: deadline)
        defer { connection.close() }
        do {
            return try await connection.readFrame(deadline: deadline)
        } catch let end as RuntimeWaitEnd {
            throw ControlRuntimeTransportFailure.sent(end)
        }
    }

    package func openStream(_ request: Data, limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> ControlRuntimeStream {
        let connection = try await send(request, limits: limits, deadline: deadline)
        return ControlRuntimeStream(
            next: { deadline in try await connection.readFrame(deadline: deadline) },
            cancel: { connection.close() }
        )
    }

    /// Connects and sends one request. The server's user is checked before any byte leaves.
    private func send(_ request: Data, limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> ControlSocketConnection {
        let connection = try await connect(limits: limits, deadline: deadline)
        guard connection.peerIsSameUser else {
            connection.close()
            throw ControlRuntimeTransportFailure.notSent(.disconnected)
        }
        do {
            try await connection.writeFrame(request, deadline: deadline)
        } catch let failure as ControlSocketConnection.WriteFailure {
            connection.close()
            throw failure.anySent ? ControlRuntimeTransportFailure.sent(failure.end) : .notSent(failure.end)
        }
        return connection
    }

    /// macOS refuses a connection to a server whose queue is full with the error it gives for a server that died, so one refusal does not
    /// say which it was. A queue drains as soon as its server runs; a dead server goes on refusing. No byte was sent either way.
    private func connect(limits: ControlFrameLimits, deadline: RuntimeDeadline) async throws -> ControlSocketConnection {
        let patience = RuntimeDeadline.after(Self.refusalPatience, from: ContinuousClock.now)
        while true {
            do {
                return try ControlSocketConnection.connect(to: path, limits: limits, deadline: deadline)
            } catch let error as POSIXError {
                guard error.code == .ECONNREFUSED, patience.remaining(at: ContinuousClock.now) > .zero else {
                    throw ControlRuntimeTransportFailure.notSent(error.code == .ETIMEDOUT ? .deadlineExpired : .disconnected)
                }
            }
            guard deadline.remaining(at: ContinuousClock.now) > Self.refusalInterval else {
                throw ControlRuntimeTransportFailure.notSent(.deadlineExpired)
            }
            do { try await Task.sleep(for: Self.refusalInterval) } catch { throw ControlRuntimeTransportFailure.notSent(.cancelled) }
        }
    }
}
