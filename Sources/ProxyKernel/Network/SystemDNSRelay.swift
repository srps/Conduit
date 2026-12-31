// SPDX-License-Identifier: Apache-2.0
import Foundation

/// The helper's relay on the system's DNS port, over UDP and TCP (decision 0077). It serves one of two routes, each with
/// listeners of its own: Conduit's forwarder, or the network's servers once Conduit is gone. The pair that serves Conduit
/// knows no server, so no lookup can reach the network while Conduit has the relay.
///
/// Single-threaded by contract, as the helper's loop calls it.
package final class SystemDNSRelay {
    private enum Route: Equatable {
        case conduit(port: Int)
        case network(conduitPort: Int)
    }

    private let listenPort: Int
    private let conduitUDP = UDPRelay()
    private let conduitTCP: TCPRelay
    private let network: DNSFailoverRelay
    private var route: Route?
    /// With `listenPort` 0, the port the first bind got: a change of route must not move the relay.
    private var boundPort: Int?

    package init(
        listenPort: Int = 53,
        maximumTCPSessions: Int,
        timing: DNSFailoverTiming = .standard,
        serverEndpoint: @escaping @Sendable (String) -> DNSFailoverEndpoint = { DNSFailoverEndpoint(host: $0, port: 53) },
        droppedAtCapacity: @escaping @Sendable (Int) -> Void = { _ in },
        refusedAtCapacity: @escaping @Sendable (Int) -> Void = { _ in },
        serverSocket: @escaping @Sendable (DNSFailoverServerSocket) -> Void = { _ in }
    ) {
        self.listenPort = listenPort
        conduitTCP = TCPRelay(maximumSessions: maximumTCPSessions, refusedAtCapacity: refusedAtCapacity)
        network = DNSFailoverRelay(
            listenPort: listenPort, maximumTCPSessions: maximumTCPSessions, answersProbe: false, timing: timing,
            serverEndpoint: serverEndpoint, droppedAtCapacity: droppedAtCapacity, refusedAtCapacity: refusedAtCapacity,
            serverSocket: serverSocket
        )
        network.setMode(.vpn)
    }

    package var listeningPort: Int? { conduitUDP.listeningPort ?? network.listeningPort }

    package func isListening(_ transport: DNSFailoverTransport) -> Bool {
        switch route {
        case .conduit: transport == .udp ? conduitUDP.isRunning : conduitTCP.isRunning
        case .network: network.isListening(transport)
        case nil: false
        }
    }

    /// Sends every lookup to Conduit's forwarder. Binds nothing that already serves `port`. Throws when UDP cannot be
    /// served, and then nothing is; returns why TCP is not, if it is not.
    package func serveConduit(port: Int) throws -> String? {
        let unchanged = route == .conduit(port: port)
        network.stop()
        route = .conduit(port: port)
        if !unchanged || !conduitUDP.isRunning {
            do {
                try conduitUDP.start(listenPort: boundPort ?? listenPort, targetPort: port)
            } catch {
                stop()
                throw error
            }
            boundPort = conduitUDP.listeningPort
        }
        if !unchanged || !conduitTCP.isRunning {
            do {
                try conduitTCP.start(listenPort: boundPort ?? listenPort, targetPort: port, host: "127.0.0.1")
            } catch {
                conduitTCP.stop()
                return error.localizedDescription
            }
        }
        return nil
    }

    /// Sends every lookup to the network's servers. `conduitPort` is where Conduit was, for `status` to ask. Binds nothing
    /// that already serves, so it also repairs; returns why a half is not served, one line each.
    package func serveNetwork(conduitPort: Int) -> [String] {
        conduitUDP.stop()
        conduitTCP.stop()
        route = .network(conduitPort: conduitPort)
        let failures = network.start(listenPort: boundPort ?? listenPort, targetPort: conduitPort)
        boundPort = boundPort ?? network.listeningPort
        return failures
    }

    package func setNetworkServers(_ servers: [String]) { network.setFailoverServers(servers) }

    /// The machine's path changed, so no socket stays bound to an interface that is gone.
    package func renewServerSockets() { network.renewServerSockets() }

    package func stop() {
        conduitUDP.stop()
        conduitTCP.stop()
        network.stop()
        route = nil
    }

    /// Whether Conduit's own port is served, whichever route lookups take: launch recovery reads a refusal there as an owner that is gone.
    package func status() throws -> DNSRelayStatus {
        switch route {
        case .conduit: try conduitUDP.status()
        case .network(let port) where network.isListening(.udp): try UDPRelay.status(targetPort: port)
        case .network, nil: .notRunning
        }
    }
}
