// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The client side of the control socket (decision 0078). Each exchange opens its own connection and closes it after the reply. A
/// subscription keeps its connection until it is cancelled or ends.
package struct ControlSocketTransport: ControlRuntimeTransport {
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
        let connection: ControlSocketConnection
        do {
            connection = try ControlSocketConnection.connect(to: path, limits: limits, deadline: deadline)
        } catch let error as POSIXError {
            throw ControlRuntimeTransportFailure.notSent(error.code == .ETIMEDOUT ? .deadlineExpired : .disconnected)
        }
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
}
