# 0067: CI runs what a change needs, and code cannot leave its model behind

- Date: 2026-12-27
- Decision: accepted (owner, 2026-12-27, [#426](https://github.com/srps/Conduit/pull/426))
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

A pull request should be checked in a few minutes. Two things kept it from that.

- #424 added an hourly timer to `RuntimeHost.swift`. That file is on both VPN models' lists of covered files, so the TLC reference and platform jobs ran (0057), and the slowest took 36 minutes to check a model nobody had changed. Checking an unchanged model again says nothing about the code.
- Every code change ran every Mac job (0063, 0064). The longest, half of the unit tests, took 12 minutes, also for a change to the simulator alone.

The models have a different risk that no job looked for: the code changes and the model does not. Such a model still passes. The guides ask for the coverage record to be confirmed function by function, but nothing enforced it.

The owner asked for CI that knows which modules a change touches, for the models to be checked when the state machines change, and for a check that a change to covered code also updates the model.

## Decision

- **Pull requests run what they need.** `scripts/ci-changes.py` plans each Mac job from the changed files, with the paths in `CHECKS` that local runs already use. A job with nothing to do is skipped. This replaces "CI does not pick" in 0064, and extends the documentation skip of 0063.
- **In doubt, everything runs.** So does a file no check names, a pull request with no changed file, and a change to the workflows or to the scripts that choose.
- **`main` runs every Mac job.** A push to `main` and a manual run do not choose. That run catches a wrong path in the list.
- **The unit tests run in three parts**, of about equal length. They do not run for a change to an executable they do not link.
- **A model is checked when it changes.** On a pull request or push, tlx, the TLC reference and the platform jobs run for a model whose `.tla` file, or whose checks in `check.py`, changed. This replaces the gating and reference triggers of 0057. The nightly run still checks a model at its full tier when its covered code or the model changed since the last green one, and a release checks both.
- **A change to covered code must reach the model.** `scripts/check-model-drift.py` fails when covered code changed and neither the model nor its coverage record did. When no modelled step changed, the record says so and why. Comments, and spacing outside strings, do not count.
- **Coverage names functions.** `formal/vpn-detection/coverage.json` lists whole files, or the functions a model describes in a file shared with other work.

## Alternatives

- **Keep the drift check to whole files.** Of the 60 merges before this, 16 changed a covered file and no model file. Most were in two files of more than 2,000 lines that hold much else. A check that is usually wrong gets waved through.
- **Require a change to the `.tla` file.** Many changes to a covered function, such as a new log line, change no modelled step. The record is where a reviewer sees that claim.
- **Keep tlx on every pull request.** It takes two minutes, but its answer cannot change while the model does not.
- **More than five Mac jobs.** GitHub runs five macOS jobs at a time on a free account, so a sixth waits for one of them.

## Consequences

- A wrong path in `CHECKS` can now let a pull request merge without a check that would fail. The run on `main` then fails, after the merge.
- A pull request that changes a model still waits for TLC, up to about 40 minutes.
- The drift check shows that someone looked. It cannot tell whether the record is right.
- Code that should be modelled and is on no list is not noticed.

## Invariants and verification

- `scripts/test-check.py`: what CI plans for each kind of change, that it runs everything when it cannot tell, that each test class runs in one part, and that a check runs when any target it links changes, read from `Package.swift`.
- `scripts/test-ci-verdict.py`: a job skipped without a plan that says so fails the verdict.
- `scripts/test-model-drift.py`: which changes are stopped and which are let through.
- What would disprove the design: `main` failing a check that the pull request skipped, more than rarely; or a model bug found to come from drift the check let through.

## Implementation evidence

- [0070](0070-tlx-on-pull-requests-and-main.md) keeps this model selection and drift check and changes when the TLC reference and platform jobs run.
- [`scripts/ci-changes.py`](../../scripts/ci-changes.py), [`scripts/check.py`](../../scripts/check.py) and [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml).
- [`scripts/check-model-drift.py`](../../scripts/check-model-drift.py) and [`formal/vpn-detection/coverage.json`](../../formal/vpn-detection/coverage.json). Replayed over the same 60 merges, it stops 11, each naming the function that changed, and lets #424 through.

Does not prove: how long pull requests take in practice.

## Open questions

- Whether caching the build is worth its complexity. Each Mac job still builds from nothing. On the pull request for this record, each test job took about ten minutes, of which the tests were a little over four; most of the rest was the build.
