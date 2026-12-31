// SPDX-License-Identifier: Apache-2.0
import Foundation

/// What an accepted response said about who the upstream proxy is.
package enum ProxyIdentityProof: Sendable, Equatable {
    /// The scheme in use has no such proof.
    case notApplicable
    /// The response carried no proof.
    case missing
    case verified
}

/// The upstream sent a proof that we could not verify. Only codes and fixed
/// reasons can cross the worker boundary and enter the identity event.
package enum ProxyIdentityRejected: CredentialFailureClassifying, LocalizedError, Codable {
    case unsupported, noContext, malformed
    case gss(major: UInt32, minor: UInt32)
    case worker(KerberosWorkerFailure)

    package var isCredentialUnavailable: Bool { false }
    package var detail: String {
        switch self {
        case .unsupported: "unsupported"
        case .noContext: "no_context"
        case .malformed: "malformed"
        case .gss(let major, let minor): "major=\(major) minor=\(Int32(bitPattern: minor))"
        case .worker(let failure): "worker_\(failure.rawValue)"
        }
    }
    package var errorDescription: String? { "The upstream proxy failed to prove its identity (\(detail))." }
}

/// Strategy for generating Proxy-Authorization headers during the upstream 407 handshake.
/// Instances are per-connection and may hold mutable state (e.g. GSS context).
package protocol ProxyAuthenticator: AnyObject, Sendable {
    /// The HTTP auth scheme this authenticator produces (e.g. "NTLM", "Negotiate").
    var scheme: String { get }

    /// Generate the initial Proxy-Authorization header value (scheme + space + token).
    func initialToken(for host: String) throws -> String

    /// Process a 407 challenge. Returns the next `Proxy-Authorization` header value,
    /// or `nil` in two cases:
    /// - The challenge headers don't contain a scheme this authenticator handles
    ///   (e.g. NTLM authenticator receiving a Negotiate-only challenge).
    /// - The GSS context reached `GSS_S_COMPLETE` with zero-length output token,
    ///   meaning authentication is finished and no outgoing token is needed
    ///   (RFC 2744 §2.2.1: "If no token need be sent, gss_init_sec_context
    ///   will indicate this by setting the length field of the output_token to zero").
    ///
    /// In the handler 407 flow, `nil` means "no header to send" -- the handler treats
    /// this as a rejection because the proxy still expects auth. The successful
    /// mutual-auth completion leg arrives as a 200 OK (with an optional
    /// `Proxy-Authenticate` response header), not as another 407.
    func processChallenge(headerValues: [String], host: String) throws -> String?

    /// Check the proof in the `Proxy-Authenticate` headers of the response that accepted this handshake (RFC 4559 section 5).
    /// Throws `ProxyIdentityRejected` for a wrong one. Call it off the event loop when `carriesNegotiateToken(headerValues)`.
    func verifyProxyIdentity(headerValues: [String], host: String) throws -> ProxyIdentityProof

    /// Whether this authenticator can handle a `Proxy-Authenticate` header with the given scheme.
    func canHandle(scheme: String) -> Bool

    /// Discard any connection-scoped state (called on pool eviction or reconnect).
    func reset()

    /// The upstream answered this handshake's final leg with another 407:
    /// it refused the credentials rather than the scheme. An authenticator
    /// whose credentials came from a cache has it drop them, so a later
    /// handshake reads the store again.
    func credentialsRejected(host: String)
}

package extension ProxyAuthenticator {
    func credentialsRejected(host: String) {}
    func verifyProxyIdentity(headerValues: [String], host: String) throws -> ProxyIdentityProof { .notApplicable }
}

/// An authenticator with a weaker fallback scheme it would otherwise switch
/// to on a credential failure of its primary one. `AuthCredentialRetry`
/// withholds the fallback while it retries the primary, then allows it on
/// the last attempt, so a ticket that returns a moment later is used rather
/// than downgraded past.
package protocol FallbackDeferringAuthenticator: ProxyAuthenticator {
    /// `initialToken(for:)`, with the fallback permitted or not. With
    /// `allowFallback` false a primary credential failure is thrown. Reports
    /// whether the token came from the fallback, so the caller can treat a
    /// downgrade as the primary's outage rather than as a recovery.
    func initialToken(for host: String, allowFallback: Bool) throws -> (token: String, usedFallback: Bool)
}

/// `AuthenticationMode.none`: the handshake handlers send no `Proxy-Authorization` and pass a 407 to the client. `signInRequested`
/// reports each 407 they pass.
package final class NoSignInAuthenticator: ProxyAuthenticator {
    /// The auth method a connection records for an exchange made without credentials; it never marks the connection authenticated.
    package static let method = "none"

    package let scheme = NoSignInAuthenticator.method
    private let onSignInRequested: @Sendable (String) -> Void

    package init(onSignInRequested: @escaping @Sendable (String) -> Void) {
        self.onSignInRequested = onSignInRequested
    }

    package struct NoCredentials: Error {}

    package func initialToken(for host: String) throws -> String { throw NoCredentials() }
    package func processChallenge(headerValues: [String], host: String) throws -> String? { nil }
    package func canHandle(scheme: String) -> Bool { false }
    package func reset() {}

    package func signInRequested(host: String) {
        onSignInRequested(host)
    }
}

/// Whether a `Proxy-Authenticate` value carries a Negotiate token rather than the bare scheme.
package func carriesNegotiateToken(_ headerValues: [String]) -> Bool {
    headerValues.contains { value in
        let parts = value.split(whereSeparator: \.isWhitespace)
        return parts.count > 1 && parts[0].caseInsensitiveCompare("Negotiate") == .orderedSame
    }
}
