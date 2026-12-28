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
