# Verification log

What Conduit's formal verification checks, and why it changed. The user-facing
[`CHANGELOG.md`](../CHANGELOG.md) says what a release does for people who run
Conduit; this log says what the models, their bounds, their engines and the
jobs that run them establish, for people who change the code they cover.
Newest entry first.

## Format

One entry per change to what is verified: a model's actions or properties, a
bound, a mutant, a checker or its version, or the CI jobs and tiers that run
them. A change that only follows the code (a coverage-record sync with no
change to what is checked) needs no entry.

```markdown
## YYYY-MM-DD: what changed (#PR)

- Intent: the question the change answers, or the bug class it guards.
- Change: models, properties, bounds, mutants, engines or jobs, by name.
- Coverage: what is now checked that was not, or no longer is, with the
  states and depth of each new or changed completed search.
- Evidence: the runs that show it, as CI run links, commits or decision
  records.
- Limits: what it does not establish.
```

Name checks and mutants as `check.py` does, so a reader can run
`check.py --only <name>`. A decision record ([`docs/decisions/`](../docs/decisions/README.md))
holds the reasoning behind a choice; an entry here links to it rather than
repeating it.

## 2026-12-31: the DNS entry with and without a VPN (0082)

- Intent: check that one temporary entry can carry all of the Mac's DNS ([decision 0082](../docs/decisions/0082-one-temporary-dns-entry.md)). It must never outlive Conduit or the helper, never name a relay that is gone, and never let a server other than Conduit answer outside a full tunnel.
- Change: `VPNDNSOverride.tla` starts with or without a full tunnel, and follows the request that names a tunnel, the helper's reply to it and a set held until the helper lets go. New properties `KeyHasRelay`, `OffVPNOnlyConduit`, `LingeringKeyServed`, `StopEndsEntry` and `LatestSetWins`. `AsksOnlyWhileDNSOn`, `NamesOnlyWhileFollowing` and `AsksKeepUp` replace `ArmsOnlyWhileDNSOn`, `ArmsOnlyWhileFollowing` and `RestartLeavesPass`. New mutants `ov-servers-kept-off-vpn`, `ov-unusable-vpn-list-matches`, `ov-servers-come-late`, `ov-stop-drops-set-first`, `ov-held-set-outlives-newer`, `ov-failed-request-counts` and `ov-lingering-key-unserved`. Three are renamed with the code: `ov-named-before-live-set`, `ov-set-dropped-before-release` and `ov-kept-stop-asks`. `ov-unconfirmed-arm-kept` went with the arm request.
- Bounds: unchanged for every check, at both tiers. Two starting states double most searches. TLC could not finish them on hosted runners at first ([run 52910383894](https://github.com/srps/Conduit/actions/runs/52910383894), stopped after 4 hours). The size was not the cause. Under `ENABLED`, TLC works an operator's argument out again at every use, and a step of this model is a chain of such operators. `Once` now binds each link to one value. A small safety search went from over 100 s to 7 s with the same states. The platform jobs compare both engines on slower runners, so their limit is now 90 minutes instead of 45. The macOS job had passed every check and its last mutant when the old limit cancelled it ([run 52965179986](https://github.com/srps/Conduit/actions/runs/52965179986)).
- Coverage: the model found five faults in the first version of the code. Each is fixed, with a test and a mutant: `ov-unusable-vpn-list-matches`, `ov-servers-come-late`, `ov-stop-drops-set-first`, `ov-held-set-outlives-newer` and `ov-failed-request-counts`. A review found a sixth that the model had written down as intended: without a full tunnel, a key the store would not remove kept asking a Conduit that was gone. `LingeringKeyServed` and `ov-lingering-key-unserved` cover it. All 30 mutants are caught by the property they should break. Distinct states and depth:

| Check | Default | Full |
| --- | --- | --- |
| `override-safety-client` | 2,483,143 at 25 | 12,027,342 at 29 |
| `override-safety-process` | 1,295,755 at 28 | 10,747,333 at 31 |
| `override-safety-relay` | 14,734,232 at 28 | 105,565,233 at 33 |
| `override-liveness` | 4,995,062 at 31 | 42,919,947 at 34 |
| `override-helper-faults` | 3,486,370 at 31 | 43,983,360 at 37 |
| `override-dns-edit` | 1,499,870 at 26 | 80,355,463 at 32 |

- Jobs: both full tiers together now expect 151 results instead of 139: 66 from tlx, 65 from TLC, and 20 progress proofs and controls.
- Evidence: local runs with tlx 0.2.1 of the default tier with `--mutants` and of the full tier's checks.
- Limits: the network's own servers are one value that always answers. The model has no saved DNS settings, so putting an older version's servers back is covered by tests alone. It knows nothing of how macOS orders its resolvers.

## 2026-12-30: silence counts only against an upstream that answers nobody (#579)

- Intent: a site that a proxy blocks by not replying must not move other requests off that proxy, and a proxy that hangs must still step back.
- Change: `UpstreamSelection.tla` notes for each attempt whether its address answered another request since it began. `Beaten` leaves those attempts out, `BlamedForCause` requires it, and the new action property `WorkIsNoted` checks the note itself. New mutants `silent-site-blames`, `work-unnoticed` and `old-address-proves`. The other mutants, the bounds and the jobs do not change.
- Coverage: the seven checks of the design pass at the same depths with more states: `outcomes-scored` and `progress` 1,236,700 at 24, `outcomes-pac` 1,009,327 at 24, `three-upstreams` 3,176,475 at 19 (unchanged, it has one request), `three-upstreams-shared` 14,823,288 at 33, `identity` 11,311,284 at 25, `return` 193,659 at 21. All 23 mutants are caught by the property they should break.
- Evidence: local runs with tlx 0.2.1 and TLC 1.7.4. They agree on every verdict, and on states and depth for every completed search (`check.py --mutants --engine both`).
- Limits: as for #574. It describes the design ([decision 0076](../docs/decisions/0076-a-silent-upstream-that-answers-others.md)), not code, and has no durations.

## 2026-12-30: a model of the upstream selection for #310 (#574)

- Intent: show today's retry that asks the failed upstream again as a counterexample, and check the design that replaces it.
- Change: new `formal/upstream-selection/`, with `UpstreamSelectionToday.tla` (the chooser at e86b6b87), `UpstreamSelection.tla` (the route and its three rules) and a `check.py` that uses the engines and pins of `formal/vpn-detection/check.py`. No existing model, bound or job changes.
- Coverage: four searches of today's chooser must fail and do. Seven checks of the design pass, the largest with 14,783,976 distinct states at depth 33. 20 mutants are each caught by the property they should break. The bounds and counts of every check are in [the design](../docs/design-upstream-selection.md#what-the-model-checks).
- Evidence: local runs with tlx 0.2.1 and TLC 1.7.4. They agree on every verdict, and on states and depth for every completed search (`check.py --mutants --engine both`).
- Limits: it describes the design ([decision 0075](../docs/decisions/0075-how-a-request-chooses-its-upstream.md)), not code. No CI job runs it, and no coverage record ties it to Swift. It has no durations, no latency ranking and one pool.

## 2026-12-28 — Parallel VPN model checks and a trial of progress proofs

[Decision 0071](../docs/decisions/0071-parallel-vpn-model-checks.md) reduces the
time spent waiting for full model checks. The [v0.8.1 release](https://github.com/srps/Conduit/actions/runs/52183302909)
spent 110 min 54 s in the detection `rest` job. Detection now separates
`helper-liveness` and `helper-safety` at full bounds. Override separates
`relay-safety`. The combined outage still runs only on tlx and checks for
enough space before removing runner SDKs.

The independent Linux runners check the same effective models and bounds.
The [comparison](vpn-detection/ci.py) expects 60 tlx results, 59 direct TLC
results and 20 supplementary TLC results for both full tiers together.
All 45 historical mutants still have to fail on both engines through
their expected properties. The selection rules of 0070 still apply.

`NoStuckUnknown`, `VPNReconnects`, `EventuallyWithdrawn` and `KeyReturns`
use equivalent recurrence formulas. `FilesFollowVPN` still requires
stabilization. Direct positive TLC runs check liveness once the graph is
complete. The separate [detection](vpn-detection/VPNDetectionProgress.tla)
and [override](vpn-detection/VPNDNSOverrideProgress.tla) proofs require
progress on that same graph. Their controls include every temporal mutant
and a cycle between the two detection initial states. A failed lemma
needs the direct search to distinguish a broken proof from a product bug.

All 119 direct results matched the previous release on the [manual full
run](https://github.com/srps/Conduit/actions/runs/52206409402). The six
proofs reproduced these full-tier graphs. The last row is the additional
tlx-only check. Its graph is also explored by `safety-helper-outage`.

| Check | Generated | Distinct | Depth |
| --- | ---: | ---: | ---: |
| `lost-notification` | 26,303,328 | 5,746,085 | 60 |
| `liveness` | 4,771,967 | 1,091,350 | 57 |
| `liveness-helper-outage` | 47,089,681 | 8,661,142 | 59 |
| `liveness-restart-helper-outage` | 4,682,859 | 1,026,017 | 52 |
| `override-liveness` | 133,536,201 | 21,540,382 | 39 |
| `override-helper-faults` | 161,060,395 | 26,636,604 | 41 |
| `liveness-restart-helper-store-outage` | 252,611,508 | 43,855,938 | 68 |

At default bounds `lost-notification` and `liveness` explore the same
graphs as above. The restart cases run only at full bounds. The other
three direct temporal checks have smaller default graphs.

| Check | Generated | Distinct | Depth |
| --- | ---: | ---: | ---: |
| `liveness-helper-outage` | 847,506 | 197,144 | 43 |
| `override-liveness` | 11,779,244 | 2,161,265 | 37 |
| `override-helper-faults` | 8,146,689 | 1,594,756 | 36 |

From the [planner](https://github.com/srps/Conduit/actions/runs/52206409402/job/161439828331)
through the [comparison of all 139 results](https://github.com/srps/Conduit/actions/runs/52206409402/job/161450713983),
the manual run took about 27 min 05 s on commit 14fbd72b. The same interval
through the last model job on v0.8.1 took 111 min 04 s. These are single
observations on different runner allocations. They exclude the macOS build.

The [detection trial](https://github.com/srps/Conduit/actions/runs/52206409402/job/161439951096)
took 8 min 19 s and the [override trial](https://github.com/srps/Conduit/actions/runs/52206409402/job/161439951071)
took 10 min 36 s. Both include the controls. The [combined job](https://github.com/srps/Conduit/actions/runs/52206409402/job/161439950835)
found 85 GiB free and reached the checker step in 3 s. The [engine tests](../scripts/test-vpn-model-engine.py)
exercise missing or mismatched evidence and incorrect outcomes.

## 2026-12-27 — Routine pull requests and pushes to main use tlx alone

[Decision 0070](../docs/decisions/0070-tlx-on-pull-requests-and-main.md)
moves the independent comparison off the path of a routine model edit.
The same changed specs run at default bounds with mutants on tlx 0.2.1
in `-tlc` mode. A version, target or digest change to either checker
also runs the TLC 1.7.4 reference and the two arm64 platform jobs.
Nightly, manual and release runs keep their full-tier comparisons.

The models, bounds and mutants are unchanged. In a local run, tlx passed
all 13 default searches and caught all 44 mutants. At full bounds it
passed all 15 searches and caught all 45 mutants. Generated and distinct
states, depth and the properties each mutant violated matched the recorded
[default](https://github.com/srps/Conduit/actions/runs/52066690532) and
[full](https://github.com/srps/Conduit/actions/runs/52080952770) results
for both engines wherever both ran. Only tlx checks
`liveness-restart-helper-store-outage`.

A disagreement introduced by a routine model edit can now go undetected
until the next nightly. Run `check.py --engine both --mutants` to compare
the default tier locally before merging.

## 2026-12-27 — Coverage and release checks for 0.8.1

The two VPN specifications and their bounds are unchanged since 0.8.0.
Two changes affect how CI verifies them.

- [#412](https://github.com/srps/Conduit/pull/412) gives TLC a Java heap
  limit of 60% of machine memory. The reference run had exhausted the
  default heap during `override-helper-faults`. See
  [decision 0057](../docs/decisions/0057-check-the-vpn-models-with-tlx.md).
- [#426](https://github.com/srps/Conduit/pull/426) makes the PR and push
  jobs select a spec when its state machine or the shared checker changes.
  Every PR still checks the covered Swift declarations against their model
  and coverage record. A changed declaration requires an updated spec or an
  explanation in the record. Nightly runs compare covered files with the
  last green nightly. Release tags always run both full tiers. See
  [decision 0067](../docs/decisions/0067-ci-runs-what-a-change-needs.md).

### Full search results

`python3 formal/vpn-detection/check.py --engine tlx --full --mutants`
passed all 15 checks and caught all 45 mutants (21 detection, 24 override)
against the specs at `bbaf9775`. The counts below are per search. A state
can occur in more than one search.

| Check | Distinct states | Depth |
| --- | ---: | ---: |
| `safety-core` | 2,800,164 | 65 |
| `lost-notification` | 5,746,085 | 60 |
| `safety-helper-outage` | 43,855,938 | 68 |
| `safety-orchestrator` | 38,906,880 | 73 |
| `orchestrator-prompts` | 7,279,084 | 60 |
| `liveness` | 1,091,350 | 57 |
| `liveness-helper-outage` | 8,661,142 | 59 |
| `liveness-restart-helper-outage` | 1,026,017 | 52 |
| `liveness-restart-helper-store-outage` | 43,855,938 | 68 |
| `override-safety-client` | 9,001,041 | 35 |
| `override-safety-process` | 10,041,642 | 40 |
| `override-safety-relay` | 67,581,868 | 38 |
| `override-liveness` | 21,540,382 | 39 |
| `override-helper-faults` | 26,636,604 | 41 |
| `override-dns-edit` | 22,980,673 | 34 |

These results include the wake and settled-path prompts (#314), the
kept Stop (#359) and a DNS edit's rebind and follow setting (#403). The
release workflow compares tlx and TLC across five shards. Only tlx checks
`liveness-restart-helper-store-outage` in the sixth shard.

### Swift state machines

`HStopBegin` and `HStopEnd` describe a restartable Stop. A process Quit
retires the host's repair work. The three Quit cases in
[DaemonRuntimeHostTests](../Tests/ConduitTests/DaemonRuntimeHostTests.swift)
exercise cancellation before delivery, before the physical lock and after
a failed resolver clear (#465).

The DNS override model describes whether the relay stays up and the
override stays disarmed. The save belongs to the Swift workflow.
[RuntimeModuleIntentTests](../Tests/ConduitTests/RuntimeModuleIntentTests.swift)
checks 48 combinations of two overlapping Stops, the restore outcome,
Quit, counter exhaustion and the value a worker tries to write (#463).
The cases reject both a worker that compares only revision numbers and
one that ignores the saved value. [ConfigurationWorkflowPhaseTests](../Tests/ConduitTests/ConfigurationWorkflowPhaseTests.swift)
advances the clock before the timer runs to check Start and Quit cutoffs
at the store itself (#464).

The models explore bounded interleavings. They cannot establish how a
particular VPN client, helper installation or live network will behave.

## 2026-12-08: tlx checks the VPN models, TLC stays the reference

- Intent: shorten the model jobs enough to check more fault combinations,
  without losing an independent checker (decision
  [0057](../docs/decisions/0057-check-the-vpn-models-with-tlx.md)).
- Change: `check.py` runs tlx 0.2.1 in TLC-compatible mode by default and
  TLC 1.7.4 on request or where tlx has no build; `--engine both` compares
  them. Every existing check name gates on tlx. `vpn-model reference (...)`
  and `vpn-model platform (...)` run both engines when a model's covered or
  model files change, nightly and by hand; the release runs both.
- Coverage: the new full-tier check `liveness-restart-helper-store-outage`
  (detection shard `combined`, tlx only) checks `NoStuckUnknown`,
  `FilesFollowVPN` and `VPNReconnects` with two Starts, a helper outage and a
  store outage together, the case TLC never finished: 28,429,495 distinct
  states, depth 66. Every other check, bound and mutant is unchanged.
- Evidence: decision 0057 lists the runs. In CI on #357 both engines agreed
  on the states and depth of every check TLC finishes, in both tiers, and
  caught every mutant with the expected property
  ([48138201983](https://github.com/srps/Conduit/actions/runs/48138201983),
  [48139986119](https://github.com/srps/Conduit/actions/runs/48139986119)).
- Limits: a pass is bounded, as before. tlx 0.2.1 was four days old when it
  was pinned; TLC stays the reference because tlx's agreement with it is
  measured on these models, not proven. The combined check has no mutant in
  `check.py`; three liveness mutants were caught at its bounds once, by
  hand (decision 0057), and run in CI only at their own smaller bounds.
