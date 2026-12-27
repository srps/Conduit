# 0070: Use tlx alone for routine pull requests and pushes to main

- Date: 2026-12-27
- Decision: accepted (owner, 2026-12-27, commit 22656503)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

[0057](0057-check-the-vpn-models-with-tlx.md) introduced tlx with TLC as an independent reference. [0067](0067-ci-runs-what-a-change-needs.md) limited model jobs to changes that can affect their results. A model edit still waited for TLC. On [one pull request](https://github.com/srps/Conduit/actions/runs/52062075871) the slowest tlx job took 1 min 44 s and the slowest comparison took 45 min 17 s. On [a push to main](https://github.com/srps/Conduit/actions/runs/52066690532) the corresponding jobs took 1 min 16 s and 34 min 3 s. Other CI jobs run in parallel.

On 14 December the [x86_64 reference](https://github.com/srps/Conduit/actions/runs/49286074382/job/151641122385) and [arm64 comparison](https://github.com/srps/Conduit/actions/runs/49288124751/job/151648315494) reported depth 30 on tlx and 31 on TLC for `override-safety-client`. Both passed with the same 8,403,245 generated and 1,573,878 distinct states. The [arm64 retry](https://github.com/srps/Conduit/actions/runs/49288124751/job/151694869413) agreed at 30. The cause remains open.

After that discrepancy, 37 runs passed every reference and platform job on the first attempt across about 13 days, including six nightlies. Seven other runs were cancelled or had infrastructure or resource failures. The owner chose to move routine comparisons now, before the 30 days proposed in 0057.

## Decision

Keep the model selection and drift check of 0067. Change when the independent reference runs.

- A pull request or push to `main` runs the default tier with mutants on tlx alone for each changed spec. Changing the shared `check.py` selects both specs. This includes changes to bounds and mutants.
- Changing either checker's pinned version, build target or checksum also runs both engines on both specs at default bounds. The platform jobs compare the override spec on macOS arm64 and Linux arm64 beside the Linux x86_64 reference. If the base or its checker pins cannot be read, compare both engines.
- Each nightly compares the full tier of models whose covered or model files changed since the last green nightly. An unavailable baseline selects both. A manual run and a release tag always check both full tiers. The draft release still waits for all six shards.
- Keep the engines, budgets and comparison rules of 0057. The combined restart, helper and store outage still runs only on tlx. Every shared completed search must agree on generated and distinct states and depth. Each engine must catch each mutant by its expected property.

## Alternatives

Waiting for 30 days would extend the observation period at the cost of more slow checks on routine changes. Removing TLC entirely would lose the independent check on new models and checker versions.

## Consequences

A discrepancy on a model edit can first surface after merge. The nightly checks the accumulated changes, so an intermediate revision can escape comparison. A checker upgrade still has to pass the comparison before merge. Local `--engine both` remains available for an earlier comparison.

## Invariants and verification

A missing plan output must never excuse a skipped job. A change to a single platform's binary checksum must select the reference and both platform jobs. A routine spec edit starting TLC, or a release reaching the draft step without all six shards, would disprove the design.

## Implementation evidence

- [The planner](../../formal/vpn-detection/check.py) reads the old pins as literals without executing the base revision. [Selection tests](../../scripts/test-vpn-model-selection.py) exercise the event, history and pin changes in scratch Git repositories.
- [The Swift workflow](../../.github/workflows/swift.yml) and [CI verdict](../../scripts/ci-verdict.py) use `reference-matrix=none` for an intentional skip. [Verdict fixtures](../../scripts/test-ci-verdict.py) reject missing outputs and skipped comparisons that the plan required.
- [The release workflow](../../.github/workflows/release.yml) requests both engines for every shard. The [verification log](../../formal/CHANGELOG.md) records the local checks against the existing CI results.

Does not prove: that the engines agree on future model changes or that GitHub has run the revised workflow. Hosted validation is pending a model-changing pull request and the subsequent push and nightly.

## Open questions

What caused the one-level depth difference on 14 December? Keep comparing depth.
