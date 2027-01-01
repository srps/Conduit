// SPDX-License-Identifier: Apache-2.0

/// A rule another tool gave macOS: names at or under `domain` are asked of `servers`.
package struct SystemNameRule: Hashable, Sendable {
    package struct Server: Hashable, Sendable {
        /// An IP literal.
        package let address: String
        package let port: Int

        package init(address: String, port: Int = 53) {
            self.address = address
            self.port = port
        }
    }

    /// Lowercased, no trailing dot.
    package let domain: String
    /// In the order they are asked.
    package let servers: [Server]
    /// The interface the rule's network service is on; nil for a file, whose servers are wherever the routes lead.
    package let interface: String?

    package init(domain: String, servers: [Server], interface: String? = nil) {
        self.domain = domain
        self.servers = servers
        self.interface = interface
    }
}

/// What decides a name on this Mac besides Conduit, read whole. Two equal readings give the same answers.
package struct SystemNameReading: Hashable, Sendable {
    /// Two rules for one domain are asked in this order.
    package var rules: [SystemNameRule]
    /// The search domains of the services on a VPN's tunnel, in order.
    package var tunnelSearchDomains: [String]
    /// Changes whenever the hosts file does.
    package var hostsVersion: String
    /// What could not be read, so a rule may be missing: `resolver_files`, `network_services` or `hosts_file`.
    package var unreadable: [String]

    package static let empty = SystemNameReading()

    package init(
        rules: [SystemNameRule] = [], tunnelSearchDomains: [String] = [], hostsVersion: String = "", unreadable: [String] = []
    ) {
        self.rules = rules
        self.tunnelSearchDomains = tunnelSearchDomains
        self.hostsVersion = hostsVersion
        self.unreadable = unreadable
    }
}

/// How this Mac reaches a DNS server now.
package enum DNSServerPath: Hashable, Sendable {
    case thisMac
    case tunnel(interface: String)
    /// `isPrimary` on the interface of the network that trust is decided for.
    case network(interface: String, isPrimary: Bool)
    case unreachable
}

/// The machine's own name rules (decision 0085). Blocking, so never called on an event loop.
package protocol SystemNameRules: Sendable {
    func read() -> SystemNameReading
    /// The hosts file's addresses for `name`, in file order; nil when it does not list the name.
    func hostsAddresses(for name: String) -> [String]?
    /// `interface` is the rule's own, when it has one: its servers are reached through that and nothing else.
    func path(to server: String, interface: String?) -> DNSServerPath
}

/// A host without machine rules, `pm-proxy` for one.
package struct NoSystemNameRules: SystemNameRules {
    package init() {}
    package func read() -> SystemNameReading { .empty }
    package func hostsAddresses(for _: String) -> [String]? { nil }
    package func path(to _: String, interface _: String?) -> DNSServerPath { .unreachable }
}
