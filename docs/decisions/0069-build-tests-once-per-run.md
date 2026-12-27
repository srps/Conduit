# 0069: Build ConduitTests once and share the test bundle across CI shards

- Date: 2026-12-27
- Decision: accepted (owner, 2026-12-27, [#528](https://github.com/srps/Conduit/pull/528))
- Implementation: implemented
- Validation: passed
- Supersedes: none
- Superseded by: none

## Context

Under [0068](0068-pull-requests-start-from-mains-build.md), `tests (1)`, `tests (2)` and `tests (3)` each restored `main`'s 640 MiB `.build` cache and compiled `ConduitTests` independently. On a cold cache (such as PR #522 after bumping Xcode and packages, or any push to `main`), the three test jobs compiled `ConduitTests` three times from scratch:

- `tests (1)`: 421 s total (264 s build + 157 s tests, 1,230 tests)
- `tests (2)`: 603 s total (340 s build + 263 s tests, 2,049 tests)
- `tests (3)`: 571 s total (306 s build + 265 s tests, 1,469 tests)

That spent ~910 s (~15.2 min) of redundant macOS compilation across the three test shards, and rerunning a single flaky shard had to recompile before running tests.

## Decision

- **Compile `ConduitTests` once in `build-tests`.** A dedicated `build-tests` job restores `main`'s saved build on pull requests, builds `ConduitTests` once (`xcrun swift build --build-tests`), enumerates the compiled test list (`xcrun swift test --skip-build --list-tests`), packs `ConduitTests.xctest` and `test-list.txt` into `.build/test-bundle.tar` (preserving Unix permissions, symlinks and ad-hoc code signature), and uploads it as a 1-day artifact. On pushes to `main`, `build-tests` saves `.build` for future pull requests.
- **Run `tests (1)-(3)` directly through `xcrun xctest`.** Each shard downloads `test-bundle.tar`, filters `test-list.txt` using the same `PARTS` regexes in [`scripts/check.py`](../../scripts/check.py), and invokes `xcrun xctest -XCTest <classes> ConduitTests.xctest` through [`scripts/xctest-shard.py`](../../scripts/xctest-shard.py) with no SwiftPM fetch, cache restore, or compilation.
- **Keep clean `build` and local `scripts/check.py` unchanged.** The `build` job continues to build from scratch with no saved build, and local `scripts/check.py` continues to run `swift build --build-tests` once followed by `swift test --skip-build`.

## Alternatives

- **Keep compiling inside each test shard ([0068](0068-pull-requests-start-from-mains-build.md)).** Avoids ~30–45 s of VM-handoff latency on warm 1-line PRs, but duplicates compilation and 640 MiB cache restores 3× on every PR and 3× full builds on `main` and cold caches.
- **Feed `tests (1)-(3)` from the clean `build` job.** Would serialize every warm PR behind a 4.5-minute clean build instead of a ~1-minute incremental `build-tests`.
- **Transfer the entire `.build` directory and run `swift test --skip-build`.** Uploads/downloads hundreds of megabytes of intermediates and checkouts instead of only the self-contained `ConduitTests.xctest` bundle.

## Consequences

- Cuts test-target compilation from 3 runners to 1 on every PR and every push to `main`, and eliminates 3× 640 MiB cache restores in `tests (1)-(3)`.
- Rerunning one failed test shard skips compilation completely and reuses the uploaded `test-bundle` artifact.
- Adds one job-handoff boundary (~30–45 s for shard VM boot + artifact transfer) between `build-tests` and `tests (1)-(3)`.

## Invariants and verification

- [`scripts/test-xctest-shard.py`](../../scripts/test-xctest-shard.py) verifies test-list parsing, exclusive `PARTS` shard partitioning, executable-bit preservation across tar pack/unpack, `-XCTest` argument construction, non-zero exit propagation, and rejection of 0-test runs.
- [`scripts/test-check.py`](../../scripts/test-check.py), [`scripts/test-ci-verdict.py`](../../scripts/test-ci-verdict.py), and [`scripts/test-ci-changes.py`](../../scripts/test-ci-changes.py) verify `build-tests` is planned whenever tests are planned, wired into `verdict`, and skipped only when `changes.outputs.tests == 'none'`.
- Disproved by a shard executing fewer tests than `swift test` for the same `PARTS` filter, or failing to load `ConduitTests.xctest` / its embedded resource bundles on `xcode-27`.

## Implementation evidence

- [`scripts/xctest-shard.py`](../../scripts/xctest-shard.py) and [`scripts/test-xctest-shard.py`](../../scripts/test-xctest-shard.py).
- [`scripts/check.py`](../../scripts/check.py), [`scripts/ci-changes.py`](../../scripts/ci-changes.py), [`scripts/ci-verdict.py`](../../scripts/ci-verdict.py), and [`.github/workflows/swift.yml`](../../.github/workflows/swift.yml).

Validation: measured on GitHub's `xcode-27` runners in [PR #528](https://github.com/srps/Conduit/pull/528) (run [52153330771](https://github.com/srps/Conduit/actions/runs/52153330771), warm saved build restoring 1,910 of 1,920 files), strictly comparing active job execution time (`completedAt - startedAt`, discounting runner queue time):

- `build-tests`: **140 s** (7 s setup/checkout, 26 s saved-build restore, 97 s incremental `swift build --build-tests` [33.4 s compile] + `--list-tests` + packing `.build/test-bundle.tar` at 106.0 MiB with 387 classes, 4,748 tests and 2 resource bundles, 5 s artifact upload at 28.3 MiB compressed).
- `tests (1)`: **191 s** (4 s download, 171 s `xctest`, 1,230 tests, 0 failures) — vs. 305 s warm baseline (run [52154120301](https://github.com/srps/Conduit/actions/runs/52154120301)) and 439 s cold baseline (PR #522, run [52146144888](https://github.com/srps/Conduit/actions/runs/52146144888)).
- `tests (2)`: **267 s** (4 s download, 251 s `xctest`, 2,049 tests, 4 skipped, 0 failures) — vs. 336 s warm baseline and 617 s cold baseline.
- `tests (3)`: **254 s** (2 s download, 240 s `xctest`, 1,469 tests, 2 skipped, 0 failures) — vs. 411 s warm baseline and 585 s cold baseline.
- Warm-cache total active Mac test-runner compute dropped from **1,052 s (17m 32s)** to **852 s (14m 12s)** (**−200 s / −19%**), with zero-queue critical path improving from **411 s (6m 51s)** to **407 s (6m 47s)** (**−4 s**). On cold builds and pushes to `main` (PR #522 cold total 1,641 s), sharing one build eliminates ~609 s (**−37%**) of redundant compilation across shards. All 4,748 tests matched PR #522's `swift test` counts exactly.

Does not prove: cold-build `build-tests` timing on `main` directly (projected from PR #522's cold compiles) or behaviour over weeks of cache turnover.

## Open questions

None.
