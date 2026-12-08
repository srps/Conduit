// SPDX-License-Identifier: Apache-2.0
import NIOCore

/// The capture `scripts/check-handler-isolation.py` must see warned in every CI build log (decision 0056). It is the
/// #352 shape: a non-Sendable value captured by a completion that may run on another loop. The gate fails when this
/// warning is missing, because then the log came from an incremental build or the toolchain stopped reporting the
/// capture, and the gate would pass everything. Never called, and never fixed: the warning is the point. If a toolchain
/// turns this capture into an error, the warning layer of the gate is obsolete; change the rule with decision 0056
/// rather than delete this file (`docs/design-loop-confined-handlers.md`, Gate blind spots).
private final class HandlerIsolationCanaryState {
    var finished = false
}

private func handlerIsolationCanary(_ write: EventLoopFuture<Void>) {
    let state = HandlerIsolationCanaryState()
    write.whenComplete { _ in state.finished = true }
}
