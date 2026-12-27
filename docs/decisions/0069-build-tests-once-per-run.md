# 0069: Build ConduitTests once and share the test bundle across CI shards

- Date: 2026-12-27
- Decision: proposed
- Implementation: implemented
- Validation: pending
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

Does not prove: real wall-clock and runner-minute deltas on GitHub's `xcode-27` runners until measured on a PR and on `main`.

## Open questions

None.
