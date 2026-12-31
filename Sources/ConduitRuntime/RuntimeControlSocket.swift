// SPDX-License-Identifier: Apache-2.0
import ConduitControl
import ConduitShared
import Foundation
import ProxyKernel

/// One host's control service on a Unix socket, for a host no client lives in (decisions 0078 and 0080).
///
/// The host serves traffic whether or not its socket opens. A socket that cannot open is reported once for each cause and tried again
/// until it does, so the host becomes controllable as soon as the cause is gone and no connection is lost to it.
@RuntimeActor
package final class RuntimeControlSocket {
    private let server: RuntimeSocketServer
    private let retryInterval: Duration
    private weak var host: RuntimeHost?
    private var opening: Task<Void, Never>?

    /// Composes the host's one control service. A host has either this or an in-memory client.
    package init(host: RuntimeHost, path: String, profile: RuntimeServiceProfile, retryInterval: Duration = .seconds(30)) throws {
        let limits = try RuntimeSocketLimits(profile: profile)
        let composition = RuntimeControlComposition(host: host, limits: profile.limits, timing: .system, scheduling: TaskOwnerScheduling())
        host.admitsControlQuit = false
        server = RuntimeSocketServer(path: path, transport: composition.transport, limits: limits) { [eventLog = host.orchestrator.eventLog] in
            eventLog.append($0)
        }
        self.retryInterval = retryInterval
        self.host = host
    }

    /// Begins to open the socket. Call it once.
    package func open() {
        precondition(opening == nil, "a control socket opens once; make a new one to serve again")
        opening = Task { [server, retryInterval, weak host] in
            var reported: RuntimeSocketError?
            while !Task.isCancelled {
                do {
                    return try server.start()
                } catch {
                    let error = error as? RuntimeSocketError ?? .system(step: "start", code: 0)
                    if error != reported { host?.controlSocketUnavailable(error) }
                    reported = error
                }
                do { try await Task.sleep(for: retryInterval) } catch { return }
            }
        }
    }

    /// Closes the socket and returns once its path is free. Close it after the host is down, so a client may read a vanished socket as a
    /// finished stop. The host's own shutdown has flushed its events already, so the socket's last one is flushed here.
    package func close() async {
        opening?.cancel()
        await opening?.value
        await server.stop()
        await host?.flushEvents()
    }
}

extension RuntimeHost {
    fileprivate func controlSocketUnavailable(_ error: RuntimeSocketError) {
        recordLifecycle(
            RuntimeEvent(kind: .lifecycle, event: "control.socket_unavailable", detail: "reason=\(error.reason)"), level: .error
        )
        logger.log(.error, "pmctl cannot reach this daemon, which goes on serving and tries again: \(error.localizedDescription)", category: .system)
    }
}

extension RuntimeSocketError {
    /// The closed cause an event carries. A path is left to the log line.
    fileprivate var reason: String {
        switch self {
        case .pathTooLong: "path_too_long"
        case .inUse: "in_use"
        case .occupied: "occupied"
        case .system(let step, let code): "system step=\(step.replacing(" ", with: "_")) errno=\(code)"
        }
    }
}
