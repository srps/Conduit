// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import ProxyKernel

/// Why a managed system setting the runtime wrote did not land, as `platform.surface_not_applied` names it.
enum SurfaceNotApplied: String, Sendable, Equatable {
    /// The privileged helper refuses this build: its caller pin names another signing identity.
    case helperRefused = "helper_refused"
    case failed

    init(_ error: any Error) {
        if case .refused(.unauthorized, let message)? = error as? PrivilegeClientError,
           message.hasPrefix(HelperCallerRefusal.messagePrefix) {
            self = .helperRefused
        } else {
            self = .failed
        }
    }

    /// The DNS error a running forwarder shows while system DNS is not pointed at it.
    var systemDNSError: String {
        switch self {
        case .helperRefused: "System DNS not applied: the helper refuses this build. Reinstall the helper, then restart DNS."
        case .failed: "System DNS not applied"
        }
    }

    static func event(surface: String, error: any Error) -> RuntimeEvent {
        RuntimeEvent(
            kind: .config,
            event: "platform.surface_not_applied",
            detail: "surface=\(surface) reason=\(SurfaceNotApplied(error).rawValue) error=\(error.displayDescription)"
        )
    }
}
