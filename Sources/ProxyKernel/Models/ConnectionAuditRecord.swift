// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One row of `audit.ndjson` per HTTP exchange, CONNECT, Upgrade or routed SOCKS5 session (#434).
/// Each request on a persistent connection has its own ID. Retries share the request's ID.
/// A successful tunnel handshake keeps the record open until the relay ends.
///
/// The field set is a wire contract for log pipelines. Preserve field names and encodings.
/// Only the mechanism and a fixed failure class can appear here. Headers and error text stay out.
package struct ConnectionAuditRecord: Codable, Equatable, Sendable {

    /// Shared with the active row if the request reached routing.
    package var id: UUID
    /// Wall time when the exchange started.
    package var timestamp: Date
    /// Peer IP without a port, when the client channel has one.
    package var clientAddress: String?
    package var scheme: Scheme

    /// Request target or tunnel authority with URL credentials, query and fragment redacted.
    /// `<unparsed>` denotes an HTTP request that ended before routing.
    package var target: String
    /// Effective PAC routes, in order, e.g. `PROXY proxy.corp:8080; DIRECT`.
    /// Absent when the request bypassed PAC or PAC supplied no usable route.
    package var pacDecision: String?
    /// Last selected `host:port` or `DIRECT`. Absent for a refusal before selection.
    package var chosenUpstream: String?
    /// Mechanism associated with this route, such as `Negotiate`, `NTLM` or `none`.
    package var authMethod: String?

    /// Request body bytes read from the client once, plus any client-to-peer tunnel payload.
    package var bytesSent: Int
    /// Relayed response body or tunnel bytes written successfully to the client.
    package var bytesReceived: Int
    /// Monotonic elapsed time through settlement, including idle time.
    package var durationMS: Int

    /// A complete HTTP reply, including a relayed 4xx or 5xx, succeeds. Conduit refusals and
    /// interrupted exchanges carry a `RequestFailureClass` tag.
    package var outcome: Outcome

    package enum Scheme: String, Codable, Sendable {
        case http
        case https
        case connect
        case socks5
        case transparent
    }

    package enum Outcome: Equatable, Sendable {
        case success
        case failure(reason: String)
    }

    package init(
        id: UUID,
        timestamp: Date,
        clientAddress: String?,
        scheme: Scheme,
        target: String,
        pacDecision: String?,
        chosenUpstream: String?,
        authMethod: String?,
        bytesSent: Int,
        bytesReceived: Int,
        durationMS: Int,
        outcome: Outcome
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientAddress = clientAddress
        self.scheme = scheme
        self.target = target
        self.pacDecision = pacDecision
        self.chosenUpstream = chosenUpstream
        self.authMethod = authMethod
        self.bytesSent = bytesSent
        self.bytesReceived = bytesReceived
        self.durationMS = durationMS
        self.outcome = outcome
    }

    /// Canonical encoder for the audit log wire format. Sources from
    /// `CanonicalJSON.encoder()` so the audit file's `timestamp`
    /// fields encode as Unix-epoch `Double` — directly readable by
    /// Splunk / Datadog / `jq` / `date -r` without a 31-year
    /// reference-date offset.
    ///
    /// Returns a fresh instance per access: `JSONEncoder` is a
    /// reference type that is not `Sendable`, and the
    /// `CanonicalJSON.encoder()` factory explicitly documents
    /// "returns a fresh instance per call." Storing a shared
    /// `static let` would violate that contract and risk a
    /// strict-concurrency diagnostic under Swift 6 when the
    /// `FileConnectionAuditSink` encodes on its background queue.
    package static var canonicalEncoder: JSONEncoder { CanonicalJSON.encoder() }

    /// Canonical decoder paired with `canonicalEncoder`. Sources from
    /// `CanonicalJSON.decoder()` so the date strategy round-trips.
    /// Fresh instance per access for the same `Sendable` reasons as
    /// the encoder above.
    package static var canonicalDecoder: JSONDecoder { CanonicalJSON.decoder() }
}

// MARK: - Outcome Codable

extension ConnectionAuditRecord.Outcome: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case reason
    }

    private enum Kind: String, Codable {
        case success
        case failure
    }

    package init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .kind)
        switch kind {
        case .success:
            self = .success
        case .failure:
            let reason = try c.decode(String.self, forKey: .reason)
            self = .failure(reason: reason)
        }
    }

    package func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .success:
            try c.encode(Kind.success, forKey: .kind)
        case let .failure(reason):
            try c.encode(Kind.failure, forKey: .kind)
            try c.encode(reason, forKey: .reason)
        }
    }
}
