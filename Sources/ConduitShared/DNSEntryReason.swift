// SPDX-License-Identifier: Apache-2.0

/// Why the helper's key is not published: the `reason` in the reply to `serve-dns` (decision 0082).
package enum DNSEntryReason: String, Sendable, CaseIterable {
    case ownerExited = "owner_exited"
    case targetRefused = "target_refused"
    case targetSilent = "target_silent"
    /// No confirmed answer within `unverifiedSecondsToWithdraw`, the probe's own socket failing included.
    case targetUnverified = "target_unverified"
    /// The helper could not watch the owner's exit, so it dropped the request.
    case ownerUnwatched = "owner_unwatched"
    /// A full-tunnel VPN is primary and is not the one, or has not the servers, that Conduit named, so its own DNS stays first.
    case vpnChanged = "vpn_changed"
    /// The VPN's DNS key could not be read, so whether it still matches is unknown.
    case vpnUnreadable = "vpn_unreadable"
    /// The helper cannot read which network service is primary, so whether a VPN is up is unknown.
    case networkUnreadable = "network_unreadable"
    case relayStopped = "relay_stopped"
    /// Another program's entry holds Conduit's place in the store.
    case publishCollision = "publish_collision"
    case publishFailed = "publish_failed"
    /// Conduit asked for the end: a Stop, a quit, or **Manage system DNS** off.
    case stopped
    case helperStopping = "helper_stopping"
}

/// A VPN that takes all of the Mac's traffic, by its network service, and the DNS servers it published. Only one the helper would publish
/// the entry for can be made.
package struct DNSEntryTunnel: Hashable, Sendable {
    package let service: String
    package let servers: [String]

    package init?(service: String, servers: [String]) {
        guard DNSEntryValidation.isServiceID(service), service != HelperConstants.dnsEntryServiceID,
              (1...DNSEntryValidation.maximumServers).contains(servers.count),
              servers.allSatisfy(DNSEntryValidation.isTunnelServer) else { return nil }
        self.service = service
        self.servers = servers
    }
}
