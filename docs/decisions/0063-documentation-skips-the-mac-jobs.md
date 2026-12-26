# 0063: A documentation-only pull request skips the Mac jobs

- Date: 2026-12-26
- Decision: accepted (owner, 2026-12-26, #415)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Every pull request ran the `build`, `tests` and `simulator` jobs, on four macOS runners. In recent runs the slowest took 10 to 13 minutes, plus any wait for a runner. 8 of the last 60 merged pull requests changed only Markdown, which none of those jobs can judge: the one step that read documentation, the update feed's release notes, needs no Mac.

The owner asked for faster CI that suits agents, and approved skipping the Mac jobs for documentation. 0062 lets a skipped job pass only when the model plan explains it, so another planned skip needs its own record.

## Decision

- **What counts as documentation.** Everything under `docs/`, and any `.md` file outside `Sources/` and `Tests/`. Everything else is code, including `LICENSE`, `NOTICE`, `VERSION` and the workflows.
- **The skip.** A new job, `changes`, compares a pull request with its base. When every changed file is documentation, `build`, `tests` and `simulator` do not run.
- **The verdict stays closed.** `CI verdict` accepts those skips only when `changes` succeeded and said `mac=false`. Any other skip still fails it.
- **Pull requests only.** A push to `main` and a manual run always run the Mac jobs.
- **The models still run.** 0057 checks them on every pull request, and they take about a minute and a half.

## Alternatives

- **`paths-ignore` on the workflow.** The required check would never start, which blocks the merge for good (0062).
- **A list of code paths instead of documentation paths.** A new kind of file would skip the Mac jobs until someone listed it.
- **Skip on the push to `main` too.** That run is the safety net for changes that break together, and nobody waits for it.

## Consequences

- A documentation pull request waits for the Linux jobs alone.
- A code pull request starts its Mac jobs after `changes`, some seconds later.
- A Mac step that starts to read documentation would not run when only the documentation changes. Such a check belongs in `checks`.

## Invariants and verification

- A change to anything but documentation runs every Mac job. `scripts/test-ci-changes.py` holds a fixture for each kind, including code moved into `docs/` and a base that cannot be read.
- A Mac job skipped for any other reason fails the verdict; `scripts/test-ci-verdict.py` holds the fixtures.
- What would disprove the design: a documentation-only pull request that breaks a Mac job on `main`.

## Implementation evidence

- [`scripts/ci-changes.py`](../../scripts/ci-changes.py) and [`scripts/test-ci-changes.py`](../../scripts/test-ci-changes.py).
- [`scripts/ci-verdict.py`](../../scripts/ci-verdict.py) and [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml).

Does not prove: that a real documentation-only pull request merges without the Mac jobs; the pull request that adds this changes code.

## Open questions

None.
