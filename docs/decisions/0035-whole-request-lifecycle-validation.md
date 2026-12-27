# 0035: Validate combined editor lifecycle intent as one request

- Date: 2026-10-26
- Decision: accepted (owner, 2026-10-26, #186)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The private editor request carries one frozen runtime/platform input and per-module lifecycle slots.
Exact revisions and independent Stop fences were selected, but the records did not say whether one
stale slot rejects the combined request. A second client, or the same client toggling DNS during a save,
can create that race. One shared applied baseline and the mixed-input hold remain selected (0025).

After official subscription-backed Claude review, the owner selected “Whole-request validation
(Recommended)” on 2026-10-26, recorded in [#186](https://github.com/srps/Conduit/issues/186).
The [reviewed alternatives](../design-runtime-editor-admission-options.md) contain the concrete scenario.

## Decision

Reserve bounded operation capacity, then check every actionable Start/apply-while-running lifecycle
revision in the owner admission turn, before any persistence or intent change. If any is stale, reject
the entire request with the stale-revision result and preserve the client draft. Save-only slots have no
lifecycle revision. File-baseline conflict policy remains 0027; observation does not authorize overwriting.

After admission, Stop retains independent capacity and immediately fences its module. Relevant intent
includes actionable revisions and merged persisted lifecycle values, today DNS forwarderEnabled.
If changed intent invalidates an unstarted write or remaining shared apply, hold or supersede the
remaining combined operation. Keep any verified saves and report per-component persistence and
per-module outcomes honestly. Do not introduce a re-staging/retry loop for this release.

A held or failed Start leaves no pending enable authorization that reload, autosave, VPN handling or
repair can activate later. Preserve the previous Stop fence and newer controls. Only a new explicit
Start can authorize activation; rejected/held Starts are never replayed automatically. Representing a
pending Start need not clear its fence before verified persistence.

Already-started physical writes can complete; a fence is not rollback. Ordered Stop saving and any
unsaved-Stop warning remain as in 0015. A held combined operation does not stop other modules that
were already running. Ordinary snapshots must expose bounded per-module lifecycle revisions; renew
frame sizing before adopting those fields.

## Alternatives

Save values with current lifecycle intent and allow unaffected module actions to progress, reporting
stale slots separately. This improves progress under concurrent clients, but requires subtler partial
outcomes and potentially bounded re-staging while retaining one applied input. It was not selected for
this release. Silently weakening exact revisions, making save-only enable a module, or automatically
replaying Start would change approved control authority and were rejected.

## Consequences

One request has a clear causality gate and bounded work. An unrelated lifecycle action can make a
combined edit require another explicit submission, even from the same client. Saved-but-unapplied
intent requires clear presentation. The sole writer and future daemon remain reusable; a demonstrated
need for partial progress can revisit the policy without adding another writer or client-specific rules.

## Invariants and verification

Drive real workflow/client adapters and an independent bounded model through stale slots before
admission, capacity refusal, Stop during staging, partial platform persistence, and Stop after a started
write. Assert no write or intent change on pre-admission refusal; no stale unstarted write; honest saved
facts; no apply from an invalidated pair; no automatic Start after a hold. Exercise same-client toggle/
autosave races and fresh observations that cannot silently retry Start. Add actual-host pm-sim evidence.

## Implementation evidence

The [shared module owner checkpoint](../archive/verification-runtime-module-owner-2026-10-27.md)
implements the host-side rule in
[`RuntimeHostLifecycle`](../../Sources/ConduitRuntime/RuntimeHostLifecycle.swift),
[`RuntimeModuleIntents`](../../Sources/ConduitRuntime/RuntimeModuleIntent.swift) and
[`RuntimeConfigurationWorkflow`](../../Sources/ConduitRuntime/RuntimeConfigurationWorkflow.swift).
[`Actual-host reference/model and ordering tests`](../../Tests/ConduitTests/RuntimeHostInteractiveTests.swift)
and [executed guard mutations](../experiments/runtime-module-guards/README.md)
cover the selected authority and freshness rules. The client integration follows below; AppState activation remains open.
Does not prove: actual framed-client/private-editor adoption, AppState activation, RuntimeActor isolation, production service-profile selection or release readiness.

The local [actual-client checkpoint](../archive/verification-runtime-client-owner-2026-10-27.md) carries whole-request validation through [`RuntimePrivateEditor`](../../Sources/ConduitRuntime/RuntimePrivateEditor.swift), the sole workflow/store and [`RuntimeHostControlOwnerTests`](../../Tests/ConduitTests/RuntimeHostControlOwnerTests.swift). It covers stale admission, Stop before an unstarted write and honest component receipts. Complete-source review and AppState activation remain open.

### Native-client scope review (2026-10-27)

Read-only call-site review found all AppState Starts in menu, Overview or shortcut
controls using saved values; no Settings caller combines frozen Start and apply.
For this release the unused mixed private Start-plus-apply combination remains
explicitly refused as one request. This does not weaken whole-request revision
validation or add an alternate writer. Ordinary saved Start and client-facing
diagnostics remain implementation obligations before AppState activation.


Completed (2026-12-14 audit, #369): the app adopted the host's whole-request validation through [`RuntimeEditorSession`](../../Sources/Conduit/App/RuntimeEditorSession.swift) and `PrivateEditorClient` (#258). When the host refuses a configuration or preferences save as `staleRevision` or `queueFull`, it has recorded nothing. The session keeps the draft and submits it whole again under a snapshot newer than the refused attempt, at once if one arrived while the attempt was out and otherwise on the next, at most `staleRetryLimit` (3) times in a row, then stops and reports the refusal. This is a resubmission by the client of a draft the user still wants, not the re-staging inside the host that this decision deferred. The host still validates every request whole. The resubmission covers only configuration and preferences saves, so it never replays a module Start; a held or refused Start still needs a new explicit Start. The host's whole-request refusal is covered by [`RuntimeHostControlOwnerTests`](../../Tests/ConduitTests/RuntimeHostControlOwnerTests.swift) and [`RuntimeHostInteractiveTests`](../../Tests/ConduitTests/RuntimeHostInteractiveTests.swift), and the draft kept after a refusal by [`AppStateEditorModelTests`](../../Tests/ConduitTests/AppStateEditorModelTests.swift). The resubmission on either side of the snapshot, and its limit, are covered by `RuntimeEditorSessionChainTests` in the same file.

## Open questions

[0036](0036-conditional-dns-activation.md) selects conditional proxy-to-DNS startup/Restart; that choice is resolved. Production capacity,
custody/deadline and total Quit values still require actual-adapter measurement. Revisit partial progress
for demonstrated multi-client need, with explicit dependencies, bounded work and one coherent apply model.
