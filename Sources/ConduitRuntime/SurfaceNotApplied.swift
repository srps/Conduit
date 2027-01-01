// SPDX-License-Identifier: Apache-2.0
import ProxyKernel

/// Why the system proxy did not land, as `platform.surface_not_applied` names it.
enum SurfaceNotApplied: String, Sendable, Equatable {
    /// The privileged helper refuses this build: its caller pin names another signing identity.
    case helperRefused = "helper_refused"
    case failed

    init(_ error: any Error) {
        self = (error as? PrivilegeClientError)?.refusesThisBuild == true ? .helperRefused : .failed
    }

    static func event(error: any Error) -> RuntimeEvent {
        RuntimeEvent(
            kind: .config,
            event: "platform.surface_not_applied",
            detail: "surface=system_proxy reason=\(SurfaceNotApplied(error).rawValue) error=\(error.displayDescription)"
        )
    }
}
