# 0057: Check the VPN models with tlx, and keep TLC as the independent reference

- Date: 2026-12-08
- Decision: accepted (owner, 2026-12-08, #357)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

The two TLA+ models in `formal/vpn-detection/` (decisions 0048 and 0049) were checked only by TLC 1.7.4. On a four-core GitHub runner the pull-request tier took 579 s for the slowest shard (`safety-orchestrator`), and the full tier 80 to 130 minutes for the detection spec. One case had never been checked: fair liveness with two Starts, a helper outage and a store outage together, which TLC ran past 70 minutes and 12 GB without finishing.

The owner's checker comparison of 2026-12-08 (`Formal verification comparison.md` and `Checker comparison evidence.zip`, kept outside the repository with a SHA-256 manifest) measured tlx 0.2.1, a native-code TLA+ model checker, in its TLC-compatible mode (`-tlc`):

- Observed, on one four-vCPU Linux ARM64 VM, one sample each: `safety-orchestrator` 973 s with TLC and 64 s with tlx, `lost-notification` 270 s and 4.5 s, `override-helper-faults` 291 s and 6.4 s. Verdicts, generated and distinct states and depth agreed. tlx used 4.0 GiB peak resident against TLC's 2.2 GiB on the largest search, and less on the other two.
- Observed, on macOS arm64 at the separate revision b60e7ee: tlx completed all 12 full-tier configurations and caught the expected property in all 43 full-tier mutants. The combined-outage liveness case completed in 457 s over 43,855,938 distinct states at a 10 GiB memory budget and 24 GiB of spill files, 13.0 GiB peak resident; at 4 GiB and 8 GiB it stopped on the disk budget with exit 255.
- Observed: tlx names a violated temporal property (`Temporal property NoStuckUnknown was violated`, exit 13), which the harness's TLC parser counted as an unknown outcome.
- Not established: the speedup on GitHub's x86_64 runners, which the study did not measure.

The owner authorized the migration: tlx pinned and verified, in `-tlc` mode, on the supported macOS and Linux platforms; TLC kept as an accessible, independent reference with side-by-side runs on the migrating pull request and reasonable ongoing coverage; fail-closed results, named mutant expectations, every full-tier check, fair liveness and usable traces preserved; check names and release gating kept; the cost, latency and rollout written down. Other provers (Apalache, Quint, Lean) are out of scope.

## Decision

- **Engine.** `formal/vpn-detection/check.py` runs tlx 0.2.1 with `-tlc`. It fetches the release archive for macOS arm64, Linux x86_64 or Linux arm64 (glibc) from GitHub and runs the binary only when both the archive's and the binary's SHA-256 match the pinned values. `--engine auto`, the default, prints the engine it chose and falls back to TLC, saying why, on any other platform. `--engine tlx`, `tlc` and `both` choose explicitly, and CI always does.
- **Verdicts fail closed.** A check passes only when the output says the search completed with nothing on the queue, the final statistics are present and the exit status is 0. A violation counts only with its matching exit status (12 for an invariant, 11 for a deadlock, 13 for a temporal property), and a mutant must violate the property it names: tlx names it, and TLC's unnamed temporal violation counts because a mutant's configuration holds that one property alone. Anything else fails with its class: a resource or system limit (255), a parse or configuration error (150, 151), an evaluation error, a crash, a signal, or `--timeout`.
- **Comparison.** `--engine both` runs each check and mutant on tlx, then TLC, and fails on a different verdict or violated property, or, for a completed search, different generated states, distinct states or depth. Counts of a violation are not compared, because several TLC workers stop wherever the first finds one.
- **Budgets.** tlx runs at `-maxmem 4G -maxdisk 8G`, the budget the study completed every full-tier check at. A check may name a larger `Budget` with the memory and free disk a machine must have; `check.py` refuses to start it on a smaller one and says so.
- **Gating.** Every existing check name gates on tlx: `vpn-model shard (detection, rest)`, `(detection, orchestrator)`, `vpn-model (detection)` and `vpn-model (override)`, in the default tier on pull requests and pushes and the full tier nightly and by hand.
- **Reference.** `vpn-model reference (<spec>, <shard>)` runs the same tier with `--engine both` on a pull request or push that changes that spec's covered or model files, on every nightly full-tier run and on every manual run. `vpn-model platform (macos-26)` and `(ubuntu-24.04-arm)` run the override spec's default tier with both engines whenever the reference runs, so each pinned tlx build is exercised. The release's `vpn-model full (...)` jobs run `--engine both`, so TLC still gates every release beside tlx.
- **Coverage.** The full tier adds `liveness-restart-helper-store-outage`: the three fair liveness properties of `VPNDetection.tla` with two Starts, a helper outage and a store outage. It runs on tlx alone in the detection spec's `combined` shard, at `-maxmem 6G -maxdisk 24G`, and refuses to start on a machine with less than 12 GiB of memory or 26 GiB of free disk; CI frees runner disk first with `scripts/free-runner-disk.sh`. TLC skips it and says why.
- **Rollout.** This is a pilot. The pull-request reference stays on model-changing pull requests until a later decision moves it. The evidence that decision needs is a run of reference jobs with no difference; the open question below names a threshold. A new tlx version is a change to `check.py`, which is a model file of both specs, so its pull request runs the reference.

## Alternatives

- **TLC only.** Keeps one well-known checker, but the pull-request tier stays near ten minutes and the combined-outage case stays unchecked.
- **tlx only.** Fastest, but tlx 0.2.1 was four days old when pinned, and its agreement with TLC on these models is measured, not proven. Without a reference, a tlx defect that passes a broken model would go unseen.
- **tlx in its default mode.** It may apply reductions TLC lacks, so state counts can differ, and the counts are what the comparison checks.
- **Both engines on every pull request.** Every pull request would wait for TLC again. A model's results change only when its covered or model files change, which is when the reference runs.
- **A larger runner for the combined case.** No larger GitHub runner is configured for this repository, and none is needed: at 745a08a the case has 28.4M distinct states, and a 6 GiB budget completes it at 8 GB resident on a standard 16 GB runner.

## Consequences

- Pull requests that change no model file wait for tlx alone. Measured times are under Implementation evidence.
- Pull requests that change a model file also run the TLC reference and two platform jobs. Their wall time stays bounded by TLC, as before, and they cost one macOS and one Linux arm64 job more.
- The nightly and manual runs add the tlx full tier and the combined shard beside the TLC full tier. The release adds the tlx runs to each TLC shard and the combined shard. A release still waits for TLC.
- TLC's full tier of the override spec grew to about 140 minutes as one job, and a slower release runner timed it out at 180. The override spec is now three shards, `rest`, `liveness` and `helper-faults`, so its two slowest TLC checks each run in a job of their own, and the release and reference jobs allow 240 minutes. Every release still runs every check on both engines.
- CI downloads a third-party binary from GitHub on each model job. Only the pinned digests are trusted; the release carries no build attestation (`gh attestation verify` finds none). tlx is a tool, not a `Package.swift` dependency, and nothing it builds ships.
- tlx compiles generated C with the system `cc` in the background; without one it keeps its JIT, with the same results. Its native-code cache lives in `formal/.tools/tlx-cache` and tlx keeps it under 1 GiB.
- On a platform without a tlx build, `check.py` runs TLC and says so; the CI jobs name their engine, so a runner image change cannot switch it silently.

## Invariants and verification

- Each gating job passes only with tlx's verdict for every check and every mutant it selects; a selection that runs nothing fails.
- Each reference job passes only when both engines give the expected verdicts and agree on them, and on the states and depth of every completed search.
- `scripts/test-vpn-model-engine.py` runs stand-in checkers through `check.py`'s own code. It fails if a pass without the final statistics or with states left on the queue, a verdict without its exit status, a resource stop, a timeout, a count mismatch, or a mutant caught by another property is accepted. It also fails if a wrong archive or binary digest, or an archive without the binary, is installed. `scripts/test-vpn-model-selection.py` checks the shard partition of each tier, the full-only shard, the reference matrix and that the override spec's two slowest full-tier checks run alone.
- What would disprove the design: any reference run where the engines disagree, or a mutant that tlx misses and TLC catches.

## Implementation evidence

- [0070](0070-tlx-on-pull-requests-and-main.md) records the pilot results and the owner's decision on 2026-12-27 to move routine comparisons to the nightly run before the proposed 30 days. It retains the checker-upgrade, manual and release comparisons.
- [`formal/vpn-detection/check.py`](../../formal/vpn-detection/check.py): the pinned tlx builds and digests (`TLX_BUILDS`), `tlx_binary`, `outcome`, `caught`, `unfinished`, `parity`, `Budget` and `preflight`, the `--engine` and `--timeout` options, and the tlx-only `liveness-restart-helper-store-outage` check in the `combined` shard.
- [`scripts/test-vpn-model-engine.py`](../../scripts/test-vpn-model-engine.py) and [`scripts/test-vpn-model-selection.py`](../../scripts/test-vpn-model-selection.py), run by `vpn-model plan` and the release plan.
- [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml) (`vpn-model-*` jobs), [`.github/workflows/release.yml`](../../.github/workflows/release.yml) (`vpn-model full`) and [`scripts/free-runner-disk.sh`](../../scripts/free-runner-disk.sh).
- [`formal/CHANGELOG.md`](../../formal/CHANGELOG.md), the verification log, records what this changes in coverage.

Local runs at 745a08a on an 18-core M5 Max shared with other work, so the times are not a benchmark:

- Default tier, `--engine both --mutants`: all 12 checks passed on both engines with the same generated and distinct states and depth (for example `safety-orchestrator` 193,110,280 generated, 35,877,420 distinct, depth 72, matching the TLC counts CI recorded before this change), and all 39 mutants were caught by both. 15 minutes wall, TLC most of it.
- `liveness-restart-helper-store-outage` on tlx: 158,911,423 generated, 28,429,495 distinct, depth 66. At `-maxmem 8G` with 18 workers: 234 s, 11.0 GB resident, no spill. At `-maxmem 6G` with 4 workers: 275 s, 7.97 GB resident, 5.5 GiB peak spill files.
- Negative control for that check: three liveness mutants' edits at its bounds were caught on tlx. `correction-failure-dropped` violated `FilesFollowVPN`. `retry-skips-unknown` and `c-bootstrap-deadlock` each violated `FilesFollowVPN` and `VPNReconnects`, which tlx reports together as `Temporal properties FilesFollowVPN and VPNReconnects were violated`; the first parser counted that line as no verdict (failing closed), and `outcome` now reads it.
- Cold install: removing `formal/.tools/` and running `--engine both` fetched and verified the tlx archive, binary and `tla2tools.jar`.

- Full tier, `--engine both`, locally: the 7 detection checks that finished before the run's 30-minute limit agreed on both engines, `safety-helper-outage` among them (158,911,423 generated, 28,429,495 distinct, depth 66).

CI on #357, four-core GitHub runners:

- [Pull-request run 48138201983](https://github.com/srps/Conduit/actions/runs/48138201983), default tier: the tlx gating jobs took 33 s (`vpn-model shard (detection, rest)`), 69 s (`(detection, orchestrator)`, `safety-orchestrator` 53 s against TLC's 579 s before this change) and 44 s (`vpn-model (override)`). The reference jobs (10 to 12 minutes, TLC-bound) and the platform jobs on `macos-26` and `ubuntu-24.04-arm` found no difference between the engines.
- [Manual run 48139986119](https://github.com/srps/Conduit/actions/runs/48139986119), full tier: tlx gated in 1.5 minutes (orchestrator shard), 2.7 (rest), 4.5 (override) and 9 (combined: `liveness-restart-helper-store-outage` 431 s, the same counts as locally, with 85 GB free before `free-runner-disk.sh`). The TLC reference jobs took 11, 60 and 93 minutes. Every one of the 11 checks TLC can finish agreed with tlx on generated and distinct states and depth (for example `override-safety-relay` 361,085,425 generated, 56,293,468 distinct, depth 37: 74 s on tlx, 630 s on TLC). Both engines caught all 41 full-tier mutants with the expected property.

Override shards, after the full tier timed out on a release:

- [Release run 49048871950](https://github.com/srps/Conduit/actions/runs/49048871950): attempt 1 ran TLC about 1.5 times slower than the nightly reference (relay 1272 s, liveness 4037 s against 821 s and 2513 s) and was cancelled at 180 minutes in `override-helper-faults`; attempt 2 passed in 126 minutes. The nightly reference of the override spec as one job took about 140 minutes: TLC 111 s client, 115 s process, 821 s relay, 2513 s liveness, 4637 s helper faults, and tlx about 5 minutes in all.
- [`formal/vpn-detection/check.py`](../../formal/vpn-detection/check.py) splits the override spec into the `rest`, `liveness` and `helper-faults` shards; at the nightly times its slowest job is about 80 minutes. The release's `vpn-model full` and swift.yml's `vpn-model reference` jobs allow 240 minutes.
- [Release run 50205674920](https://github.com/srps/Conduit/actions/runs/50205674920): TLC ran out of Java heap after 2447 s in the liveness check of `override-helper-faults`, at Java's default of a quarter of the machine's memory. The nightly reference of the same day passed the same shard, and so did attempt 2 of this run, both at the default: a run is near the limit rather than always over it. `check.py` now gives TLC 60 percent.

Does not prove: that tlx and TLC agree beyond the checks and mutants run here, or on a model change still to come; the timings of a runner image other than the one measured; that the Swift code matches the models (their skills' coverage records do that).

## Open questions

- How many clean reference runs, over how long, before the pull-request reference moves to nightly only? A proposal: 20 runs without a difference, over at least 30 days.
- Whether the resolver watchdog's induction proof (Apalache, from the same comparison) joins the model jobs. It is separate work and does not depend on this decision.
