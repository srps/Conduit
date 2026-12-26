# 0064: One list of checks, run by CI and before a push

- Date: 2026-12-26
- Decision: accepted (owner, 2026-12-26, #416)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The checks were steps of `.github/workflows/swift.yml`. `AGENTS.md` told every contributor and agent to run each of those steps before pushing, by reading the workflow and copying commands. That is about thirty commands, run one after another, most of them irrelevant to a given change. In practice people ran a subset they chose by hand, and CI found the rest ten minutes later.

The owner asked for a development process that suits agents, and approved one local check command that CI shares.

## Decision

- **One list.** `CHECKS` in `scripts/check.py` holds every check: its command, its CI job, the paths it judges and its time limit. `swift.yml` runs it by job and no longer lists checks itself.
- **Local runs pick by change.** With no argument it compares the working tree with the merge base of `origin/main` and runs the checks whose paths changed. A changed file that no check names runs everything. It says what it skipped.
- **CI does not pick.** Each job runs all its checks. The only CI selection is the documentation skip of 0063.
- **Local runs overlap.** Checks that need no build run beside it, and the light checks of its products run together after it. The two test halves, the simulator scenarios and the perf gate run one at a time: run side by side on a 12-core Mac, `UpstreamPoolFlapResetTests` and the `browser-retained-pac` scenario failed, and each passed every run on its own.
- **A failed check does not stop the others,** in CI or here. Checks that need a failed build are reported as failed, not run on stale products.
- **The VPN models stay in their own jobs** (0057). The command says when a change reaches them.

## Alternatives

- **Keep one workflow step per check, each calling the script.** The GitHub page shows a time per step, but every new check then needs two edits.
- **Put the list in the `Makefile`.** It has no way to choose by changed file, and hides which check failed in a parallel run.
- **Choose checks in CI too.** Pull requests would finish sooner, but a wrong path in the list would then let a broken change merge.

## Consequences

- Adding a check is one entry. `scripts/test-check.py` fails when a `check-*` or `test-*` script is on no list.
- The GitHub page shows one step per job. The log folds each check, and ends with the errors of the failed ones.
- A wrong path in the list skips a check locally. CI still runs it.
- `updater-signed` runs only in CI unless named, because it changes the keychain search list while it runs.
- An incremental build does not repeat compiler warnings, so locally `handler-isolation` reads the build log only after a clean build.

## Invariants and verification

`scripts/test-check.py` holds these:

- Every check script is on the list, and `swift.yml` runs each job of the list once.
- An unknown changed file runs everything, and a check runs when its own script changes.
- A check that fails, hangs or cannot start is reported as failed, and its child processes are stopped.

What would disprove the design: a change that passes `scripts/check.py --all` and then fails one of these jobs in CI for a reason other than the machine.

## Implementation evidence

- [`scripts/check.py`](../../scripts/check.py) and [`scripts/test-check.py`](../../scripts/test-check.py).
- [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml): the `checks`, `build`, `tests` and `simulator` jobs.

Does not prove: that no timing test fails locally while other work loads the machine.

## Open questions

- When the tests that fail under load are fixed (#381), the test halves and the simulator can run side by side, which about halves a full local run.
