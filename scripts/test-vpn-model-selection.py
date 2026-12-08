#!/usr/bin/env python3
"""Tests for formal/vpn-detection/check.py's selection of checks, mutants and CI shards.

Runs no TLC: it checks that the shards split each tier with nothing lost or run twice, and
that a selection naming nothing, or something unknown, fails instead of passing empty.
"""
import contextlib
import importlib.util
import io
import sys
import unittest
from pathlib import Path

CHECK_PY = Path(__file__).resolve().parent.parent / "formal" / "vpn-detection" / "check.py"
spec = importlib.util.spec_from_file_location("vpn_model_check", CHECK_PY)
check = importlib.util.module_from_spec(spec)
sys.modules["vpn_model_check"] = check
spec.loader.exec_module(check)


def names(selection):
    checks, mutants = selection
    return [c.name for c, _ in checks] + [m.name for m, _ in mutants]


def quietly(fn, *args, **kwargs):
    with contextlib.redirect_stdout(io.StringIO()):
        return fn(*args, **kwargs)


class ShardTests(unittest.TestCase):
    def test_shards_partition_every_tier(self):
        for spec in check.SPECS.values():
            for full in (frozenset(), frozenset({spec.name})):
                whole = names(check.select(spec=spec.name, full_specs=full, mutants=True))
                parts = [n for shard in spec.shards
                         for n in names(check.select(spec=spec.name, shard=shard, full_specs=full, mutants=True))]
                self.assertEqual(sorted(parts), sorted(whole), (spec.name, full))
                self.assertEqual(len(parts), len(set(parts)), (spec.name, full))

    def test_orchestrator_shard_holds_its_check_and_mutants(self):
        got = names(check.select(spec="detection", shard="orchestrator", mutants=True))
        self.assertIn("safety-orchestrator", got)
        for mutant in ("b3-failure-before-stop-dropped", "wake-recovers-blind", "blinded-keeps-sweeps",
                       "orchestrator-before-files", "orchestrator-order-unchecked"):
            self.assertIn(mutant, got)
        rest = names(check.select(spec="detection", shard="rest", mutants=True))
        self.assertNotIn("safety-orchestrator", rest)
        self.assertIn("safety-core", rest)

    def test_every_mutant_is_kept(self):
        full = frozenset(check.SPECS)
        self.assertEqual(sorted(names(check.select(full_specs=full, mutants=True))[len(check.CHECKS):]),
                         sorted(m.name for m in check.MUTANTS))

    def test_matrix_lists_every_shard(self):
        self.assertEqual(check.matrix("detection"),
                         {"include": [{"spec": "detection", "shard": s} for s in check.DETECTION.shards]})
        self.assertEqual(len(check.matrix("all")["include"]), sum(len(s.shards) for s in check.SPECS.values()))

    def test_validate_passes(self):
        check.validate()


class FailClosedTests(unittest.TestCase):
    def assertExits(self, fn, *args, **kwargs):
        with self.assertRaises(SystemExit) as raised:
            quietly(fn, *args, **kwargs)
        self.assertNotIn(raised.exception.code, (0, None))

    def test_unknown_names_exit(self):
        self.assertExits(check.select, only="no-such-check")
        self.assertExits(check.select, spec="no-such-spec")
        self.assertExits(check.select, spec="detection", shard="no-such-shard")
        self.assertExits(check.select, spec="override", shard="orchestrator")
        self.assertExits(check.select, full_specs={"no-such-spec"})
        self.assertExits(check.matrix, "no-such-spec")
        self.assertExits(check.matrix, "")

    def test_shard_needs_spec(self):
        self.assertExits(check.select, shard="orchestrator")

    def test_empty_selection_exits(self):
        self.assertExits(check.select, only="ov-no-age-gate", spec="detection")
        self.assertExits(check.select, only="safety-core", spec="detection", shard="orchestrator")

    def test_full_only_check_needs_full_or_only(self):
        self.assertNotIn("liveness-restart-helper-outage", names(check.select(spec="detection")))
        self.assertEqual(names(check.select(only="liveness-restart-helper-outage")),
                         ["liveness-restart-helper-outage"])


class LostNotificationTests(unittest.TestCase):
    def test_one_check_holds_every_property(self):
        combined = check.CHECK_NAMED["lost-notification"]
        self.assertEqual(combined.invariants, check.SAFETY)
        self.assertEqual(combined.properties, check.LIVENESS)
        self.assertIn("SPECIFICATION Spec", combined.config())

    def test_old_names_run_the_combined_check(self):
        for old in ("safety-lost-notification", "liveness-lost-notification"):
            self.assertEqual(names(quietly(check.select, only=old)), ["lost-notification"])


# Why each rule exists, where its reasoning is recorded, and how to fix a failure. A failing test class prints these
# after unittest's report, so whoever hits it can fix it cleanly, or see that the rule no longer serves its intent.
WHY = {
    ShardTests: (
        "shards-partition",
        "check.py owns the CI shards, so swift.yml and release.yml list none (#353). A check or mutant in no shard would "
        "never run in CI, and one in two shards would run twice, with every job still green.",
        "#353 (a5347f7); formal/vpn-detection/check.py",
        "give the check a shard in check.py (a mutant runs in its check's shard), then compare `check.py --matrix all` "
        "with the jobs you expect"),
    FailClosedTests: (
        "fail-closed",
        "A selection that named an unknown check, spec or shard, or that ran nothing, passed empty: a green model job "
        "that checked nothing (#353).",
        "#353 (a5347f7); formal/vpn-detection/check.py",
        "make select() and matrix() exit non-zero on the unknown name or empty selection"),
    LostNotificationTests: (
        "lost-notification-merged",
        "safety-lost-notification and liveness-lost-notification ran the same bounds twice; one lost-notification check "
        "holds every safety invariant and liveness property, and --only keeps the old names working (#353).",
        "#353 (a5347f7)",
        "keep SAFETY and LIVENESS in the lost-notification check, and map the old names to it in check.py"),
}

CHANGE_THE_RULE = (
    "These rules keep the TLA+ model jobs honest. If one no longer serves that, change check.py, the workflows and this "
    "script together. Do not get past a rule by removing a shard, a mutant or a test."
)

if __name__ == "__main__":
    result = unittest.main(exit=False).result
    broken = {type(test) for test, _ in result.failures + result.errors if type(test) in WHY}
    for case in sorted(broken, key=lambda case: case.__name__):
        rule, why, see, fix = WHY[case]
        print(f"FAIL [{rule}] {case.__name__} failed (above)\n  fix: {fix}\n  why: {why}\n  see: {see}", file=sys.stderr)
    if broken:
        print(f"\n{CHANGE_THE_RULE}", file=sys.stderr)
    sys.exit(not result.wasSuccessful())
