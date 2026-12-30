// SPDX-License-Identifier: Apache-2.0
import Foundation

public struct ControlDaemonMetadata: Codable, Sendable, Equatable {
    public var processID: Int
    public var executableName: String
    public var startedAt: Date?

    public init(
        processID: Int,
        executableName: String,
        startedAt: Date? = nil
    ) {
        self.processID = processID
        self.executableName = executableName
        self.startedAt = startedAt
    }
}

public struct ControlDaemonStatus: Codable, Sendable, Equatable {
    public var daemon: ControlDaemonMetadata?
    public var configGeneration: Int
    public var profileName: String
    public var state: String
    public var activeUpstream: String?
    public var healthSummary: String
    public var directModeCause: String
    public var isDirectMode: Bool
    public var bindings: ControlBindings
    public var metrics: ControlMetrics
    public var dnsRunState: String
    public var dnsQueryCount: Int
    public var dnsCacheHitCount: Int
    public var tunnelsRunState: String
    public var tunnelActiveCount: Int
    public var tunnelSessionCount: Int
    public var lastAuthOutcome: String?
    public var lastAuthFallbackReason: String?

    private enum CodingKeys: String, CodingKey {
        case daemon
        case configGeneration
        case profileName
        case state
        case activeUpstream
        case healthSummary
        case directModeCause
        case isDirectMode
        case bindings
        case metrics
        case dnsRunState
        case dnsQueryCount
        case dnsCacheHitCount
        case tunnelsRunState
        case tunnelActiveCount
        case tunnelSessionCount
        case lastAuthOutcome
        case lastAuthFallbackReason
    }

    public init(
        daemon: ControlDaemonMetadata? = nil,
        configGeneration: Int = 0,
        profileName: String,
        state: String,
        activeUpstream: String? = nil,
        healthSummary: String,
        directModeCause: String,
        isDirectMode: Bool,
        bindings: ControlBindings,
        metrics: ControlMetrics,
        dnsRunState: String,
        dnsQueryCount: Int,
        dnsCacheHitCount: Int,
        tunnelsRunState: String,
        tunnelActiveCount: Int,
        tunnelSessionCount: Int,
        lastAuthOutcome: String? = nil,
        lastAuthFallbackReason: String? = nil
    ) {
        self.daemon = daemon
        self.configGeneration = configGeneration
        self.profileName = profileName
        self.state = state
        self.activeUpstream = activeUpstream
        self.healthSummary = healthSummary
        self.directModeCause = directModeCause
        self.isDirectMode = isDirectMode
        self.bindings = bindings
        self.metrics = metrics
        self.dnsRunState = dnsRunState
        self.dnsQueryCount = dnsQueryCount
        self.dnsCacheHitCount = dnsCacheHitCount
        self.tunnelsRunState = tunnelsRunState
        self.tunnelActiveCount = tunnelActiveCount
        self.tunnelSessionCount = tunnelSessionCount
        self.lastAuthOutcome = lastAuthOutcome
        self.lastAuthFallbackReason = lastAuthFallbackReason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            daemon: try container.decodeIfPresent(ControlDaemonMetadata.self, forKey: .daemon),
            configGeneration: try container.decodeIfPresent(Int.self, forKey: .configGeneration) ?? 0,
            profileName: try container.decode(String.self, forKey: .profileName),
            state: try container.decode(String.self, forKey: .state),
            activeUpstream: try container.decodeIfPresent(String.self, forKey: .activeUpstream),
            healthSummary: try container.decode(String.self, forKey: .healthSummary),
            directModeCause: try container.decode(String.self, forKey: .directModeCause),
            isDirectMode: try container.decode(Bool.self, forKey: .isDirectMode),
            bindings: try container.decode(ControlBindings.self, forKey: .bindings),
            metrics: try container.decode(ControlMetrics.self, forKey: .metrics),
            dnsRunState: try container.decode(String.self, forKey: .dnsRunState),
            dnsQueryCount: try container.decode(Int.self, forKey: .dnsQueryCount),
            dnsCacheHitCount: try container.decode(Int.self, forKey: .dnsCacheHitCount),
            tunnelsRunState: try container.decode(String.self, forKey: .tunnelsRunState),
            tunnelActiveCount: try container.decode(Int.self, forKey: .tunnelActiveCount),
            tunnelSessionCount: try container.decode(Int.self, forKey: .tunnelSessionCount),
            lastAuthOutcome: try container.decodeIfPresent(String.self, forKey: .lastAuthOutcome),
            lastAuthFallbackReason: try container.decodeIfPresent(String.self, forKey: .lastAuthFallbackReason)
        )
    }
}

public struct ControlBindings: Codable, Sendable, Equatable {
    public var proxyHost: String?
    public var proxyPort: Int?
    public var socksHost: String?
    public var socksPort: Int?
    public var localPACHost: String?
    public var localPACPort: Int?
    public var dnsHost: String?
    public var dnsPort: Int?

    public init(
        proxyHost: String? = nil,
        proxyPort: Int? = nil,
        socksHost: String? = nil,
        socksPort: Int? = nil,
        localPACHost: String? = nil,
        localPACPort: Int? = nil,
        dnsHost: String? = nil,
        dnsPort: Int? = nil
    ) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.socksHost = socksHost
        self.socksPort = socksPort
        self.localPACHost = localPACHost
        self.localPACPort = localPACPort
        self.dnsHost = dnsHost
        self.dnsPort = dnsPort
    }
}

public struct ControlMetrics: Codable, Sendable, Equatable {
    public var requestsHandled: Int
    public var failedRequests: Int
    public var openConnections: Int
    public var inboundConnections: Int
    public var successfulRecoveries: Int

    public init(
        requestsHandled: Int,
        failedRequests: Int,
        openConnections: Int,
        inboundConnections: Int,
        successfulRecoveries: Int
    ) {
        self.requestsHandled = requestsHandled
        self.failedRequests = failedRequests
        self.openConnections = openConnections
        self.inboundConnections = inboundConnections
        self.successfulRecoveries = successfulRecoveries
    }
}

public enum ControlSocket {
    public static let fileName = "control.sock"
    /// The largest reply or stream frame a control client accepts, and the largest a server sends (decision 0030).
    package static let maxReplyBytes = 65_536

    public static func path(in stateDirectory: URL) -> String {
        stateDirectory.appendingPathComponent(fileName).path
    }
}

public struct ControlRuntimeEvent: Codable, Sendable, Equatable {
    public var timestamp: Date
    public var kind: String
    public var event: String
    public var detail: String?
    /// The typed value behind `event` for a migrated family (decision 0013).
    /// Additive: nil for a legacy event and for every record written before the field.
    package var typed: ControlTypedRuntimeEvent?

    public init(
        timestamp: Date,
        kind: String,
        event: String,
        detail: String? = nil
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.event = event
        self.detail = detail
        self.typed = nil
    }

    package init(
        timestamp: Date,
        kind: String,
        event: String,
        detail: String?,
        typed: ControlTypedRuntimeEvent?
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.event = event
        self.detail = detail
        self.typed = typed
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp, kind, event, detail, typed
    }

    /// The v1 layout, unchanged. A `typed` value that is present, even as `null`,
    /// must be valid and must agree with `kind`, `event` and `detail`: a disagreement
    /// throws, so one event never reads one way as text and another as its typed value.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        kind = try container.decode(String.self, forKey: .kind)
        event = try container.decode(String.self, forKey: .event)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        if container.contains(.typed) {
            let value = try container.decode(ControlTypedRuntimeEvent.self, forKey: .typed)
            guard !Self.disagrees(value, kind: kind, event: event, detail: detail) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .typed, in: container,
                    debugDescription: "the typed payload disagrees with the event's kind, name or detail"
                )
            }
            typed = value
        }
    }

    /// Refuses to write a typed value that its own outer fields contradict.
    public func encode(to encoder: any Encoder) throws {
        if let typed, Self.disagrees(typed, kind: kind, event: event, detail: detail) {
            throw EncodingError.invalidValue(self, .init(
                codingPath: encoder.codingPath,
                debugDescription: "the typed payload disagrees with the event's kind, name or detail"
            ))
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encode(kind, forKey: .kind)
        try container.encode(event, forKey: .event)
        try container.encodeIfPresent(detail, forKey: .detail)
        try container.encodeIfPresent(typed, forKey: .typed)
    }

    private static func disagrees(
        _ typed: ControlTypedRuntimeEvent,
        kind: String,
        event: String,
        detail: String?
    ) -> Bool {
        typed.kind != kind || typed.name != event || typed.detail != detail
    }

    public var humanDescription: String {
        let stamp = Self.formatTimestamp(timestamp)
        if let detail, !detail.isEmpty {
            return "\(stamp) [\(kind)] \(event) \(detail)"
        }
        return "\(stamp) [\(kind)] \(event)"
    }

    private static func formatTimestamp(_ timestamp: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: timestamp)
    }
}

public enum ControlEventLog {
    public static let fileName = "events.ndjson"
    /// The generation `fileName`'s last rotation ended: the events before the oldest in `fileName`.
    public static let previousFileName = "events.ndjson.1"

    /// Where `eventsFile`'s last rotation left its previous generation.
    public static func previousGeneration(of eventsFile: URL) -> URL {
        eventsFile.deletingLastPathComponent().appendingPathComponent(eventsFile.lastPathComponent + ".1")
    }

    public static func path(in stateDirectory: URL) -> String {
        stateDirectory.appendingPathComponent(fileName).path
    }
}
