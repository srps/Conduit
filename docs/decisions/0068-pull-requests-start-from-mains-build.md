# 0068: Pull requests start from main's build

- Date: 2026-12-27
- Decision: accepted (owner, 2026-12-27, [#427](https://github.com/srps/Conduit/pull/427))
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

After 0067 a change to the core code still took about ten minutes to check. Each Mac job compiled the whole package first, which took four to five minutes on GitHub's runners, and the tests in it about as long.

A build saved from another checkout can be reused, if the files that did not change keep the modification times it was made with. Measured on GitHub's runners on 2026-12-27, with about 20 seconds to download the saved build included:

| Change | From a saved build | From scratch |
| --- | --- | --- |
| None | 43 s | 273 s |
| The body of one kernel function | 61 s | 273 s |
| A new type in the kernel, which every target that imports it recompiles for | 182 s | 273 s |

## Decision

- **`main` saves its build, and pull requests start from it.** The first test job of a push to `main` saves `.build` when its tests pass. On a pull request the test, simulator and packaging jobs restore the newest one for the same Xcode, architecture and packages. With none, they build from scratch.
- **Content decides what is unchanged.** `scripts/saved-build.py` records the hash and time of each source file beside the build. After a restore, only a file with the same hash gets its old time back. Every other file is compiled.
- **Something always builds from scratch.** The `build` job never restores, so each pull request that changes code is compiled once from nothing. No job on `main` restores.
- **Packaging has its own job.** The app-entry, bundle, updater, helper and setup-script checks leave the `build` job, which had become the longest.

## Alternatives

- **Build once and hand it to the other jobs.** They would all wait for a build from scratch, so a pull request would take no less time.
- **Set times from the commit that last changed each file.** A file changed and changed back, or a rebased branch, can then look unchanged when it is not.
- **Save builds from pull requests too.** Each takes about 640 MB of the 10 GB GitHub keeps for the repository, and they would push out the ones `main` saved.
- **Leave out the editor index.** It made no difference to the build time.

## Consequences

- SwiftPM's incremental build can be wrong in a way a clean one is not. The `build` job would catch a compile error it hid, and `main` a test result.
- The first pull request after a change of Xcode or of a package builds from scratch until `main` has saved a build.
- There are six Mac jobs, and GitHub runs five at a time on a free account, so one can wait for another to end.

## Invariants and verification

- `scripts/test-saved-build.py`: an edited, uncommitted or new file keeps its new time; an unchanged one gets its old time back.
- `scripts/ci-verdict.py` and its test cover the new job.
- What would disprove the design: a pull request that passes and then fails on `main` in a clean build of the same code.

## Implementation evidence

- [`.github/actions/saved-build/action.yml`](../../.github/actions/saved-build/action.yml), [`scripts/saved-build.py`](../../scripts/saved-build.py) and [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml).
- One run of the real jobs on GitHub's runners on 2026-12-27, with one kernel function changed, passed with the same tests as before: test parts 304 to 334 s (460 to 650 s from scratch on the runs of #426), simulator 435 s (585 to 625 s), packaging 265 s.

Does not prove: how long pull requests take over time.

## Open questions

None.
