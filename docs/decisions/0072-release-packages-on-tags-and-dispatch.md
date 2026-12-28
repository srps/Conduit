# 0072: Build release packages on version tags and manual runs

- Date: 2026-12-28
- Decision: accepted (owner, 2026-12-28, commit 36eebd3e)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Changing the release workflow in [#554](https://github.com/srps/Conduit/pull/554) started a [release build](https://github.com/srps/Conduit/actions/runs/52211228017) alongside [Swift CI](https://github.com/srps/Conduit/actions/runs/52211227991). The release build occupied another Mac, repeated the full test suite and built optimized binaries even though the change only affected the Linux model jobs.

## Decision

Run **Release packages** on pushes of `v*.*.*` tags and on manual dispatch. This applies even when a pull request changes `VERSION`, the updater or the release workflow itself. Keep Swift CI's existing packaging checks on pull requests and pushes to `main` under [0067](0067-ci-runs-what-a-change-needs.md).

## Alternatives

Narrowing the old path list would still repeat the full build on some pull requests. Keeping manual dispatch lets the release owner choose when to test the distribution package before tagging.

## Consequences

Manual branch builds exercise the optimized PAC tests, ZIP, disk image and update feed with ad-hoc signing and a throwaway update key. Without a manual run, a failure specific to those steps can first surface on the tag.

## Invariants and verification

A pull request or branch push starting Release packages would contradict this decision. Only a tag push may create a draft, and it must still wait for the signed build and full VPN comparison from [0071](0071-parallel-vpn-model-checks.md).

## Implementation evidence

The [release workflow](../../.github/workflows/release.yml) retains its tag filter and manual trigger. The [Swift workflow](../../.github/workflows/swift.yml) and [check list](../../scripts/check.py) still select ordinary packaging checks. The [selection fixtures](../../scripts/test-ci-changes.py) cover a `VERSION` edit and the [verdict fixtures](../../scripts/test-ci-verdict.py) check the draft dependency. The [release guide](../../CONTRIBUTING.md#package-a-release) explains how to test a branch.

Does not prove: that the next tagged package will build or pass release signing.

## Open questions

None.
