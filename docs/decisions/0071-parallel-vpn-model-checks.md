# 0071: Run the VPN checkers in parallel and test progress proofs alongside TLC

- Date: 2026-12-28
- Decision: accepted (owner, 2026-12-28, commit e972107f)
- Implementation: implemented
- Validation: passed
- Supersedes: none
- Superseded by: none

## Context

The [v0.8.1 release](https://github.com/srps/Conduit/actions/runs/52183302909) waited 110 min 54 s for [one detection job](https://github.com/srps/Conduit/actions/runs/52183302909/job/161365674561). The preceding nightly took 215 min 06 s for [the same group of checks](https://github.com/srps/Conduit/actions/runs/52080952770/job/161037393314). The [combined outage](https://github.com/srps/Conduit/actions/runs/52183302909/job/161365674557) spent 125 s removing SDKs when 85 GiB was already free.

The owner asked to shorten the full runs and evaluate faster proof techniques while keeping TLC as the independent reference. The event policy of [0070](0070-tlx-on-pull-requests-and-main.md) and the coverage requirements of [0057](0057-check-the-vpn-models-with-tlx.md) still apply.

## Decision

Run the Linux x86_64 tlx and TLC searches on independent runners. At full bounds, give detection helper liveness, detection helper safety and override relay safety their own jobs. A mutant follows the check whose bounds it uses. Offer long TLC jobs first where capacity is limited. Job order is immaterial to correctness.

Rebuild the expected cases from the checkout independently of the matrix. Each producer records its commit, workflow run and attempt, engine version and pinned digest, the digest of each effective module and configuration set, exit status, output and elapsed time. The comparison rechecks the verdicts and requires an empty queue, equal generated and distinct state counts and equal depth on every shared completed search. Reject absent, duplicate, stale and unexpected evidence. The draft release depends on this comparison and on every producer succeeding.

Keep ordinary pull requests and main pushes on tlx alone. Checker upgrades still compare both engines at default bounds and run the platform comparisons. Nightlies still select changed models. Manual runs and tags check both full tiers. Only tlx checks the combined restart, helper and store outage. Skip SDK removal when the spill filesystem has the configured minimum plus one GiB for installing tools. Keep the final memory and disk preflight.

### Direct temporal searches

For each of four properties of the form `P ~> Q`, a false `Q` implies `P`. At every position either `Q` already holds or `P` requires `Q` later. Conversely, recurring `Q` suffices for every `P`. Write these properties as `[]<>Q` so TLC can share a temporal branch. Keep `FilesFollowVPN` as `<>[]FilesMatch`. A passing temporal search needs one final liveness scan. Historical faults retain early scans and the original named expectations.

### Supplementary progress checks

At full bounds also run TLC on all six shared positive temporal searches with the same initial states, transitions, safety invariants and deadlock checks. Add an invariant and a boxed action property. These check reachable states and edges, including edges to previously seen states. They impose no state or action constraint.

- **Detection.** Every state-changing step must strictly decrease a lexicographic rank. A finite graph then permits only a constant suffix. On a constant suffix weak fairness rules out any fair action that remains enabled for a state change. At every state with no such action, require all three suffix predicates, including permanent agreement of the files.
- **Override.** Activity can continue forever. A violation needs a suffix with a permanently bad published key or a permanently missing key. Changing the key ends that suffix. While the same obligation stays bad, require a selected, individually weakly fair action to be enabled for a state change. Every state-changing edge decreases a finite rank or ties while preserving the choice and excluding the selected action. Eventually only ties and stuttering could remain, contradicting weak fairness.

A successful proof must agree with the direct graph. Each of the 13 temporal bugs must break the expected lemma for its own obligation. An artificial cycle between two initial states must break the detection descent. A failed lemma blocks the comparison. Diagnose it with direct TLC, since a correct model can outgrow a particular rank.

## Alternatives

Serial engine pairs need less coordination but repeat tlx work on the reference path and add both durations. Reusing an earlier result could shorten a release at the cost of a new trust decision. Replacing direct TLC with the progress checks would lose an independent temporal search and its counterexamples. Keep both while evaluating the proofs.

## Consequences

The full run uses more concurrent Linux runners and small, short-lived artifacts. The comparison prints per-search timings in the run summary. Queue delays and the slowest individual search still bound the speedup. If a producer must be rerun, rerun the full workflow so the comparison receives a single attempt. A new temporal regression may surface later in a positive search because the scan waits for the complete graph.

## Invariants and verification

The full comparison requires 60 tlx results, 59 direct TLC results and 20 supplementary results. All 45 original mutants still run directly on both engines. Losing a search, treating a failed proof as a temporal counterexample, changing the reachable graph or allowing a draft without complete evidence would disprove the design.

## Implementation evidence

- [Selection and engine execution](../../formal/vpn-detection/check.py) and [disk preparation](../../scripts/free-runner-disk.sh) preserve the budgets and split only the full tier.
- [Detection](../../formal/vpn-detection/VPNDetectionProgress.tla) and [override](../../formal/vpn-detection/VPNDNSOverrideProgress.tla) define the lemmas. [The proof runner](../../formal/vpn-detection/progress.py) checks their fairness dependencies and runs the negative controls.
- [The comparison](../../formal/vpn-detection/ci.py) checks independent reports in [Swift CI](../../.github/workflows/swift.yml) and [release CI](../../.github/workflows/release.yml). [Selection tests](../../scripts/test-vpn-model-selection.py), [engine and evidence tests](../../scripts/test-vpn-model-engine.py) and [verdict tests](../../scripts/test-ci-verdict.py) exercise the failure paths.

Validation: the [hosted manual run](https://github.com/srps/Conduit/actions/runs/52206409402) on commit 14fbd72b passed both full tiers, both platform checks and the [comparison of all 139 results](https://github.com/srps/Conduit/actions/runs/52206409402/job/161450713983). The [verification log](../../formal/CHANGELOG.md) records the comparison with the previous release.

Does not prove: a fixed speedup across runner allocations, unbounded liveness or that a progress proof can replace a direct temporal search.

## Open questions

Whether to replace any direct TLC search with a progress proof requires separate evidence and a new decision.
