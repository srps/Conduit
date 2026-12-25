# 0062: Require one CI verdict before a merge to main

- Date: 2026-12-25
- Decision: accepted (owner, 2026-12-25, #410)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Nothing stopped a merge before CI finished. `main` had no protection, and #354 merged 24 minutes before its build passed. Of the last 58 merged pull requests, the median merged 3 minutes after its build went green, so the build's 30 minutes were the time to merge. That build was one job that ran every check in sequence.

The owner asked for faster merges that are verified first, and authorized protecting `main` and turning on auto-merge.

## Decision

- **One required check.** `main` takes changes through pull requests only, and requires the check `CI verdict` from `.github/workflows/swift.yml`. No other check is required by name, so jobs can be split, renamed or sharded without a settings change.
- **The verdict fails closed.** It waits for every other job in the workflow. A job that failed or was cancelled fails it. A skipped job fails it too, unless the model plan's output says there was nothing for that job to do.
- **Auto-merge is on.** A pull request can be set to merge once the verdict passes.
- **Branches need not be up to date with `main`.** The push build on `main` catches two changes that pass alone and break together.
- **The owner can bypass, on a pull request only.** This is for an emergency fix while CI is broken. A direct push to `main` is refused for everyone.

## Alternatives

- **Require each job by name.** Every split or rename would need a settings change, and GitHub counts a skipped required job as passing.
- **Require branches to be up to date.** Each merge would make every other open pull request run CI again. Reconsider if `main` breaks from merges that passed alone.
- **Require the release and slow-drain workflows too.** They run only for some paths. A required check that never starts blocks the merge for good.
- **Require an approving review.** The owner is the only maintainer and cannot approve their own pull request.

## Consequences

- A flaky test now blocks a merge until its job is rerun, so the test-timing work in #381 and #326 matters more.
- A pull request that changes a model file waits for the TLC reference jobs, up to about 50 minutes (0057).
- A pull request uses four macOS runners instead of one, and builds the package four times. Runner minutes are free while the repository is public.
- The repository settings are not in the repository. Losing the ruleset brings back unverified merges with no failing check.

## Invariants and verification

- Every job in `swift.yml` is in the verdict's `needs`. `scripts/test-ci-verdict.py` fails when one is missing.
- A failed, cancelled or unexplained skipped job never gives a green verdict; the same script holds a fixture for each.
- Each XCTest runs in exactly one half of the `tests` job, because one pattern is `--filter` in one half and `--skip` in the other.
- What would disprove the design: a pull request merged by the normal path with a job that did not pass.

## Implementation evidence

- [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml): the `checks`, `build`, `tests`, `simulator` and `verdict` jobs.
- [`scripts/ci-verdict.py`](../../scripts/ci-verdict.py) and [`scripts/test-ci-verdict.py`](../../scripts/test-ci-verdict.py).

Does not prove: that the ruleset on GitHub still matches this record.

## Open questions

None.
