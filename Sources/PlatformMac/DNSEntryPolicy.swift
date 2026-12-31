// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import ProxyKernel

/// What Conduit wants of the helper's DNS, as the last DNS Start, Stop or switch left it.
package enum DNSServing: Hashable, Sendable {
    case off
    /// A Stop or a switch-off is putting services back, and the relay answers them until it is done.
    case ending
    case entry
    /// The relay alone, for services an older version left on 127.0.0.1 and a Stop could not put back (decisions 0053 and 0082).
    case relay
}

package enum DNSEntryAsk: Hashable, Sendable {
    /// `tunnel` is the full-tunnel VPN whose names the forwarder can answer.
    case entry(port: Int, tunnel: DNSEntryTunnel?)
    case relay(port: Int)

    package var tunnel: DNSEntryTunnel? {
        if case .entry(_, let tunnel) = self { return tunnel }
        return nil
    }
}

package struct DNSEntryInputs: Sendable {
    package var serving: DNSServing
    /// Nil while the forwarder does not run. The helper sees that for itself, and takes the entry back when the forwarder stays away.
    package var forwarderPort: Int?
    /// The VPN gate: whether split-DNS entries are in use at all.
    package var entriesWanted: Bool
    package var reading: PushedResolverReading
    package var serversInUse: Set<String>

    package init(
        serving: DNSServing,
        forwarderPort: Int?,
        entriesWanted: Bool = false,
        reading: PushedResolverReading = PushedResolverReading(),
        serversInUse: Set<String> = []
    ) {
        self.serving = serving
        self.forwarderPort = forwarderPort
        self.entriesWanted = entriesWanted
        self.reading = reading
        self.serversInUse = serversInUse
    }
}

/// Asking is intent; the helper publishes and withdraws the entry by itself (decision 0082).
package enum DNSEntryPolicy {
    /// Nil when there is nothing to ask.
    package static func ask(_ input: DNSEntryInputs) -> DNSEntryAsk? {
        guard let port = input.forwarderPort else { return nil }
        switch input.serving {
        case .off, .ending: return nil
        case .relay: return .relay(port: port)
        case .entry: return .entry(port: port, tunnel: tunnel(input))
        }
    }

    /// Every server must be in use, so internal names reach the tunnel's servers before public names leave them.
    private static func tunnel(_ input: DNSEntryInputs) -> DNSEntryTunnel? {
        guard input.entriesWanted else { return nil }
        let fullTunnels = input.reading.resolvers.filter(\.overridesPrimary)
        guard fullTunnels.count == 1, let tunnel = fullTunnels.first,
              tunnel.servers.allSatisfy(input.serversInUse.contains) else { return nil }
        return DNSEntryTunnel(service: tunnel.serviceID, servers: tunnel.servers)
    }
}
