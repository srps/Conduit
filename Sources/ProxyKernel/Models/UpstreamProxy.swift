// SPDX-License-Identifier: Apache-2.0
import Foundation

package enum AuthenticationMode: String, Codable, CaseIterable, Identifiable {
    case ntlmv2
    case systemNegotiated
    /// Sends no credentials; a 407 goes to the client as the upstream sent it (decision 0060).
    case none

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .ntlmv2:
            return "NTLMv2"
        case .systemNegotiated:
            return "System Negotiated"
        case .none:
            return "None"
        }
    }
}

package enum SystemProxyMode: String, Codable, CaseIterable, Identifiable {
    case manual
    case pac

    package var id: String { rawValue }
}

package struct UpstreamProxy: Codable, Hashable, Identifiable {
    package var id: UUID
    package var name: String
    package var host: String
    package var port: Int
    package var enabled: Bool
    package var priority: Int

    /// The file keys of one upstream, which the runtime file schema reads (`ConfigurationFileSchema`).
    package enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, host, port, enabled, priority
    }

    package init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int,
        enabled: Bool = true,
        priority: Int
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.enabled = enabled
        self.priority = priority
    }

    package var displayName: String {
        "\(host):\(port)"
    }

    package var endpoint: String {
        displayName
    }
}

package struct DomainDNSEntry: Codable, Hashable, Identifiable {
    package var id: UUID
    package var domain: String
    package var servers: [String]
    package var enabled: Bool

    /// The file keys of one DNS entry, which the runtime file schema reads (`ConfigurationFileSchema`).
    package enum CodingKeys: String, CodingKey, CaseIterable {
        case id, domain, servers, enabled
    }

    package init(
        id: UUID = UUID(),
        domain: String,
        servers: [String],
        enabled: Bool = true
    ) {
        self.id = id
        self.domain = domain
        self.servers = servers
        self.enabled = enabled
    }
}
