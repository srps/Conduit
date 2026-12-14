# Verification log

What Conduit's formal verification checks, and why it changed. The user-facing
[`CHANGELOG.md`](../CHANGELOG.md) says what a release does for people who run
Conduit; this log says what the models, their bounds, their engines and the
jobs that run them establish, for people who change the code they cover.
Newest entry first.

## Format

One entry per change to what is verified: a model's actions or properties, a
bound, a mutant, a checker or its version, or the CI jobs and tiers that run
them. A change that only follows the code (a coverage-record sync with no
change to what is checked) needs no entry.

```markdown
## YYYY-MM-DD: what changed (#PR)

- Intent: the question the change answers, or the bug class it guards.
- Change: models, properties, bounds, mutants, engines or jobs, by name.
- Coverage: what is now checked that was not, or no longer is, with the
  states and depth of each new or changed completed search.
- Evidence: the runs that show it, as CI run links, commits or decision
  records.
- Limits: what it does not establish.
```

Name checks and mutants as `check.py` does, so a reader can run
`check.py --only <name>`. A decision record ([`docs/decisions/`](../docs/decisions/README.md))
holds the reasoning behind a choice; an entry here links to it rather than
repeating it.

## 2026-12-08: tlx checks the VPN models, TLC stays the reference

- Intent: shorten the model jobs enough to check more fault combinations,
  without losing an independent checker (decision
  [0057](../docs/decisions/0057-check-the-vpn-models-with-tlx.md)).
- Change: `check.py` runs tlx 0.2.1 in TLC-compatible mode by default and
  TLC 1.7.4 on request or where tlx has no build; `--engine both` compares
  them. Every existing check name gates on tlx. `vpn-model reference (...)`
  and `vpn-model platform (...)` run both engines when a model's covered or
  model files change, nightly and by hand; the release runs both.
- Coverage: the new full-tier check `liveness-restart-helper-store-outage`
  (detection shard `combined`, tlx only) checks `NoStuckUnknown`,
  `FilesFollowVPN` and `VPNReconnects` with two Starts, a helper outage and a
  store outage together, the case TLC never finished: 28,429,495 distinct
  states, depth 66. Every other check, bound and mutant is unchanged.
- Evidence: decision 0057 lists the runs. In CI on #357 both engines agreed
  on the states and depth of every check TLC finishes, in both tiers, and
  caught every mutant with the expected property
  ([48138201983](https://github.com/srps/Conduit/actions/runs/48138201983),
  [48139986119](https://github.com/srps/Conduit/actions/runs/48139986119)).
- Limits: a pass is bounded, as before. tlx 0.2.1 was four days old when it
  was pinned; TLC stays the reference because tlx's agreement with it is
  measured on these models, not proven. The combined check has no mutant in
  `check.py`; three liveness mutants were caught at its bounds once, by
  hand (decision 0057), and run in CI only at their own smaller bounds.
