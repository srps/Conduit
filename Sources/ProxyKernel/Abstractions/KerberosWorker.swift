// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Private, inherited channels to one instance of the same executable. The
/// platform transports opaque frames, not passwords or exported GSS contexts.
package protocol KerberosWorkerLaunching: Sendable {
    func launch() throws -> any KerberosWorkerChannel
}

package protocol KerberosWorkerChannel: Sendable {
    /// One exchange at a time per lane. A proof must never queue behind KDC lookup.
    func exchange(_ frame: SecretBytes, on lane: KerberosWorkerLane) throws -> SecretBytes
    /// Interrupt both lanes if either loses framing. Idempotent and nonblocking.
    func close()
}

package enum KerberosWorkerLane: Sendable {
    case initiate, finish

    package static let argument = "--conduit-kerberos-handshakes"
    /// Twice the largest accepted token, with room for framing and the service name.
    /// Refuse a longer frame before allocating its body.
    package static let maximumFrameBytes = 256 * 1024
}

/// Only fixed categories cross the event/log boundary. An IPC or capacity
/// failure is never evidence that a credential is missing.
package enum KerberosWorkerFailure: String, Error, LocalizedError, CredentialFailureClassifying, Codable {
    case launch, identity, timeout, disconnected, framing, capacity, context, provider

    package var isCredentialUnavailable: Bool { false }
    package var errorDescription: String? { "Kerberos handshake worker failed (\(rawValue))." }
}
