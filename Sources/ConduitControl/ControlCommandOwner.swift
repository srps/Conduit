// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import ProxyKernel
import RuntimeEvents

/// The owner's synchronous answer to one command. The owner records its own fence here, and it starts no
/// effect. Every newly received Stop reaches the owner, including one that would coalesce, because the owner
/// alone decides whether the candidate stop is still the current session fence.
package enum ControlOwnerFenceResult: Sendable, Equatable {
    /// The owner fenced the offered operation as the current one. The pending candidate of the same module, if any,
    /// is settled as superseded by it. A queued candidate is dropped unstarted, and a running one keeps its slot
    /// until it quiesces, so the new operation launches only after that.
    case admitted
    /// The owner keeps the pending candidate as the current operation. The service joins the request to it.
    case joinedCandidate
    case rejected(ControlRejectionCode)
}

/// The owner's two reports for one launched effect. `settled` is the logical outcome. `quiesced` is the physical fact
/// that the owner has no work left for the operation. Both are idempotent, and the first settlement is the one that
/// counts. `quiesced` may arrive without `settled`, and the service then closes the operation as an internal failure.
/// A report may only be used after its effect was launched, and it changes nothing once the operation has closed.
@RuntimeActor
package struct ControlEffectReport {
    package let settled: @RuntimeActor (ControlOperationOutcome) -> Void
    package let quiesced: @RuntimeActor () -> Void
}

/// A closed fault the service reports to the owner, which is the canonical producer of diagnostics. Each case names the site
/// that failed. A fault carries no command body, no payload and no error text, so it cannot leak what the service held.
package enum ControlServiceFault: Sendable, Equatable {
    /// A command that the service was given could not be encoded. Nothing was recorded, and nothing reached the fence.
    case submitCommandNotEncodable
    /// An operation outcome could not be encoded. The measured internal failure stands in for it in the lookup and the control log.
    case outcomeNotEncodable
    /// A collection's rows could not be built or encoded during a capture. The read is answered as an internal failure, and nothing is stored.
    case projectionNotEncodable
    /// The owner's rows for a capture disagree with its kind or with the snapshot's exact total, in the same owner turn. The owner
    /// broke its own invariant, so nothing is stored, and the read is answered as an internal failure, not as a capacity refusal.
    case projectionCountMismatch
    /// The owner's snapshot names another incarnation than the service's. Nothing is read from it, and the read is an internal failure.
    case snapshotIncarnationMismatch
    /// The owner's snapshot now reports a different exact total for a revision that the service holds with its own total. A revision
    /// is immutable, so the owner broke its invariant. The retained rows are not served, not replaced, and not recaptured.
    case revisionTotalChanged
    /// The collection ledger's byte accounting disagrees with the row sets it holds. That is the service's own bug, not the owner's, and
    /// it is not a capacity answer. The read is answered as an internal failure; a corrupted internal state has no unchanged-state guarantee.
    case collectionAccountingMismatch
    /// The service's count of ordinary operations awaiting quiescence was already zero when an ordinary operation quiesced. Admission raises
    /// that count and only quiescence lowers it, so this is the service's own accounting bug, not the owner's. Nothing goes below zero, and
    /// the fault is delivered after the whole transaction.
    case quiescenceAccountingMismatch
    /// The owner's snapshot could not be encoded, so nothing is retained. The read or the open is an internal failure.
    case snapshotNotEncodable
    /// The owner's snapshot is larger than the slot's declared bound. The projection is bounded, so the owner broke its invariant.
    case snapshotOverBound
    /// The owner reported a different body under a presentation revision the service already holds. Nothing is retained.
    case snapshotRevisionConflict
    /// The owner reported a presentation revision older than the one the service holds. Nothing is retained.
    case snapshotRevisionRegressed
}

/// The one owner of intent and lifecycle, seen from the service. `RuntimeHost` conforms (`RuntimeHostControlOwner.swift`): its fence is
/// the host's own synchronous admission, which precedes launch recovery and any I/O. A fake owner in tests proves the service's contract,
/// not the host's fence.
@RuntimeActor
package protocol ControlCommandOwner: AnyObject {
    var incarnation: ControlHostIncarnation { get }

    /// The current safe projected state. It is captured in the same owner turn as the caller's registration. Nil when the owner cannot
    /// project its state; the owner reports why itself, and the service answers that read as an internal failure, never a stale value.
    func snapshot() -> ControlRuntimeSnapshot?

    /// The projection of one collection, frozen in the same owner turn as the snapshot that names its revision and total: the job holds
    /// that turn's value and no owner state, so it runs off the owner. It projects through the shared bounded projection, which stops at
    /// the first row past a bound, so an over-budget capture is never built in full. The service refuses an over-budget answer as a whole
    /// capture, never truncated. An internal failure is a closed fault. The service asks only after the exact total passed the row bound.
    func rowSource(for kind: ControlCollectionKind) -> RuntimeRowSource

    /// Synchronous admission and fence. `candidate` is the pending stop of the same module, when one exists. `request` is the client's
    /// request ID, which the admitted work names in every store context it reaches (decision 0018).
    /// It starts no effect and calls no report.
    func fence(
        _ command: ControlRuntimeCommand,
        request: ControlRequestID,
        operation: ControlOperationID,
        candidate: ControlOperationID?
    ) -> ControlOwnerFenceResult

    /// A closed fault the service detected. The owner decides how it is diagnosed. The service never waits on the answer.
    func serviceFault(_ fault: ControlServiceFault)

    /// Launches the effect of one admitted operation. The service calls it once per launch, in a later owner turn, and
    /// the operation's record is final before the call. The command is handed over here, and the service releases its own
    /// copy at this launch. A queued operation holds its command only until it launches or is dropped, and that is bounded
    /// by the queue capacities. The owner reports through `report`.
    func startEffect(
        _ command: ControlRuntimeCommand,
        operation: ControlOperationID,
        report: ControlEffectReport
    )

    /// Launches a private editor update the owner admitted through `RuntimeServiceCore.submitPrivate`. The owner holds its frozen input
    /// under `operation`; the service never held it.
    func startPrivateEffect(operation: ControlOperationID, report: ControlEffectReport)

    /// Whether `requestID` is a final save the quit's open window reserved and has not admitted (decision 0015). Only such an update goes
    /// into the quit's partition: the window bounds it to its declared IDs, so it never waits on ordinary capacity. Every other update,
    /// after the latch too, is ordinary work.
    func reservesQuitFlush(_ requestID: ControlRequestID) -> Bool
}

extension ControlCommandOwner {
    /// An owner with no quit window reserves no flush.
    package func reservesQuitFlush(_ requestID: ControlRequestID) -> Bool { false }
}

extension ControlServiceFault {
    /// The event a host records for this fault: one case for one, with no default, so a new fault fails to compile here.
    package var event: RuntimeEvent {
        let recorded: RuntimeServiceFault = switch self {
        case .submitCommandNotEncodable: .submitCommandNotEncodable
        case .outcomeNotEncodable: .outcomeNotEncodable
        case .projectionNotEncodable: .projectionNotEncodable
        case .projectionCountMismatch: .projectionCountMismatch
        case .snapshotIncarnationMismatch: .snapshotIncarnationMismatch
        case .revisionTotalChanged: .revisionTotalChanged
        case .collectionAccountingMismatch: .collectionAccountingMismatch
        case .quiescenceAccountingMismatch: .quiescenceAccountingMismatch
        case .snapshotNotEncodable: .snapshotNotEncodable
        case .snapshotOverBound: .snapshotOverBound
        case .snapshotRevisionConflict: .snapshotRevisionConflict
        case .snapshotRevisionRegressed: .snapshotRevisionRegressed
        }
        return RuntimeEvent(payload: .runtimeService(.fault(recorded)))
    }
}
