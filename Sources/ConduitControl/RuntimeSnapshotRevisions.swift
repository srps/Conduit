// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import ProxyKernel

/// The presentation revision of a host's control snapshots, and the last snapshot stamped with it. The revision moves only when a
/// projection differs from the last one, so the service's slot never sees two bodies under one revision. It holds one snapshot, replaced
/// in place, and no history. A nil `last` means the current revision has no body yet: nothing was projected, or a settlement reserved it.
package struct RuntimePresentationRevision {
    package private(set) var revision = 0
    package private(set) var last: ControlRuntimeSnapshot?
    /// Whether the latest projection failed, so its diagnostic is recorded once per failure episode. A stamped projection clears it.
    package private(set) var failing = false

    /// `revision` is the first revision, 0 for a host; a test seeds it near `Int.max` to reach exhaustion.
    package init(revision: Int = 0) {
        precondition(revision >= 0, "a presentation revision is never negative")
        self.revision = revision
    }

    /// `projected` is stamped with the current revision. An equal projection answers the last snapshot; a different one takes the next
    /// revision, and a body for a revision that has none takes that revision. Nil when a changed body needs a revision past the maximum:
    /// the read fails closed rather than reuse a revision for a different body.
    package mutating func stamp(_ projected: ControlRuntimeSnapshot) -> ControlRuntimeSnapshot? {
        if let last, last == projected {
            failing = false
            return last
        }
        var stamped = projected
        if last != nil {
            guard revision < Int.max, let next = ControlPresentationRevision(rawValue: revision + 1) else { return nil }
            revision += 1
            stamped.stamp.presentationRevision = next
        }
        last = stamped
        failing = false
        return stamped
    }

    /// Records a failed projection. True only when it begins a failure episode, so the caller records its diagnostic once.
    package mutating func projectionFailed() -> Bool {
        defer { failing = true }
        return !failing
    }

    /// A settlement that no projection reflects yet takes the next revision, with no body, so the first projection after it takes that
    /// revision and a subscriber holding an older one knows its view is not current. Repeated reservations before that projection name
    /// the same revision, which reflects them all. False at the maximum, where no newer revision exists.
    package mutating func reserveUnprojected() -> Bool {
        guard last != nil else { return true }
        guard revision < Int.max else { return false }
        revision += 1
        last = nil
        return true
    }

    /// How `command` settled, cited at the revision that reflects it. `projected` says whether the caller could project its state in this
    /// turn. When it could not, the settlement reserves the next revision, which the first projection after it takes; the last body, from
    /// before the settlement, is never cited. At the maximum no revision can reflect it, so it fails closed.
    package mutating func outcome(
        of command: ControlRuntimeCommandKind, result: ControlCommandResult, projected: Bool
    ) -> ControlOperationOutcome {
        if !projected, !reserveUnprojected() { return .failed(.internalFailure) }
        guard let cited = ControlPresentationRevision(rawValue: revision) else {
            preconditionFailure("a presentation revision is never negative")
        }
        do {
            return .completed(try ControlCompletion(command: command, presentationRevision: cited, result: result))
        } catch {
            preconditionFailure("a command settles with its own result kind")
        }
    }
}

/// One collection's revision: the kernel value it was taken from, and a counter that moves whenever that value differs. The value is the
/// kernel's own copy-on-write storage, so an unchanged collection compares in constant time and the host keeps no projected rows.
private struct RuntimeCollectionRevisionTracker<Source: Equatable> {
    private var source: Source?
    private var revision = 0
    /// Set once a change needed a revision past the maximum. A revision names one body for its whole life, so none is reused; the
    /// collection then reports no captured revision for the rest of this host's life.
    private var exhausted = false

    mutating func revision(for current: Source) -> ControlCollectionRevision? {
        if let source, source == current {
            return exhausted ? nil : ControlCollectionRevision(rawValue: revision)
        }
        if source != nil {
            if revision == Int.max { exhausted = true }
            if !exhausted { revision += 1 }
        }
        source = current
        return exhausted ? nil : ControlCollectionRevision(rawValue: revision)
    }
}

/// The revisions a host's snapshots pin for its four collections, each taken in the snapshot's own owner turn. A page freezes its rows'
/// input in that turn too (`rowSource`), so the rows projected later are exactly the revision's.
package struct RuntimeCollectionRevisions {
    private var activeConnections = RuntimeCollectionRevisionTracker<ActiveConnectionStore>()
    private var upstreamHealth = RuntimeCollectionRevisionTracker<[UpstreamRuntimeStatus]>()
    private var tunnelBindings = RuntimeCollectionRevisionTracker<[TunnelBindingInfo]>()
    private var tunnelDNSHosts = RuntimeCollectionRevisionTracker<TunnelDNSOverrideStatus>()

    package init() {}

    package mutating func revisions(of snapshot: ProxyOrchestratorSnapshot) -> ControlCollectionRevisions {
        ControlCollectionRevisions(
            activeConnections: activeConnections.revision(for: snapshot.activeConnections),
            upstreamHealth: upstreamHealth.revision(for: snapshot.upstreamStatuses),
            tunnelBindings: tunnelBindings.revision(for: snapshot.bindings.tunnels),
            tunnelDNSHosts: tunnelDNSHosts.revision(for: snapshot.tunnelDNSOverrideStatus)
        )
    }
}
