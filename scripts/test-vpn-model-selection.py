#!/usr/bin/env python3
"""Tests for formal/vpn-detection/check.py's selection of checks, mutants and CI shards.

Runs no model checker: it checks that the shards split each tier with nothing lost or run twice, and
that a selection naming nothing, or something unknown, fails instead of passing empty.
"""
import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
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


class Case(unittest.TestCase):
    def assertExits(self, fn, *args, **kwargs):
        with self.assertRaises(SystemExit) as raised:
            quietly(fn, *args, **kwargs)
        self.assertNotIn(raised.exception.code, (0, None))


class PlanTests(Case):
    """Run the workflow's CLI against real Git history without fetching or starting either checker."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="vpn-model-plan-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull)
        self.harness = self.root / "formal/vpn-detection/check.py"
        self.harness.parent.mkdir(parents=True)
        self.harness.write_text(CHECK_PY.read_text())
        self.harness.with_name("coverage.json").write_text(json.dumps(
            {"detection": ["Monitor.swift"], "override": ["Publisher.swift"]}))
        for path in (self.root / "Monitor.swift", self.root / "Publisher.swift",
                     self.harness.with_name("VPNDetection.tla"), self.harness.with_name("VPNDNSOverride.tla")):
            path.write_text(path.name)
        self.git("init", "-q")
        self.git("add", ".")
        self.git("commit", "-qm", "base")

    def git(self, *args):
        subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test@example.invalid", *args],
                       cwd=self.root, env=self.env, check=True)

    def assertPlan(self, event, specs, *, compare=False, full=False, base="HEAD"):
        result = subprocess.run([sys.executable, str(self.harness), "--ci-plan", event, base],
                                cwd=self.root, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        outputs = dict(line.split("=", 1) for line in result.stdout.splitlines())
        self.assertEqual(outputs["full"], json.dumps(full))
        for name in check.SPECS:
            self.assertEqual(outputs[name], json.dumps(name in specs), result.stderr)
        self.assertEqual(json.loads(outputs["detection-matrix"]), check.matrix("detection", full=full))
        if compare:
            self.assertNotEqual(outputs["reference-matrix"], "none", result.stderr)
            self.assertEqual(json.loads(outputs["reference-matrix"]),
                             check.reference_matrix(specs, full), result.stderr)
        else:
            self.assertEqual(outputs["reference-matrix"], "none", result.stderr)

    def test_only_changed_models_run_on_tlx(self):
        for event in ("pull_request", "push"):
            self.assertPlan(event, [])
        self.harness.with_name("VPNDetection.tla").write_text("new state machine")
        self.assertPlan("pull_request", ["detection"])
        self.assertPlan("push", ["detection"])
        self.git("restore", "formal/vpn-detection/VPNDetection.tla")
        self.harness.with_name("VPNDNSOverride.tla").write_text("new state machine")
        self.assertPlan("pull_request", ["override"])
        self.assertPlan("push", ["override"])
        self.git("restore", "formal/vpn-detection/VPNDNSOverride.tla")
        self.harness.write_text(CHECK_PY.read_text() + "\n# changed shared checks\n")
        self.assertPlan("pull_request", ["detection", "override"])
        self.assertPlan("push", ["detection", "override"])

    def test_upgrading_either_checker_includes_both_models_and_the_reference(self):
        source = CHECK_PY.read_text()
        digests = [digest for build in check.TLX_BUILDS.values() for digest in build[1:]]
        for pin in (check.TLA_VERSION, check.TLA_SHA256, check.TLX_VERSION, *digests):
            self.assertIn(pin, source)
            self.harness.write_text(source.replace(pin, "new-pin"))
            for event in ("pull_request", "push"):
                self.assertPlan(event, ["detection", "override"], compare=True)

    def test_base_code_is_read_as_data(self):
        source = CHECK_PY.read_text()
        self.harness.write_text('raise RuntimeError("do not run the old harness")\n' + source)
        self.git("commit", "-qam", "old code with identical pins")
        self.harness.write_text(source)
        self.assertPlan("pull_request", ["detection", "override"])

    def test_covered_code_selects_only_the_nightly_full_tier(self):
        self.assertPlan("schedule", [], full=True)
        (self.root / "Monitor.swift").write_text("new reading")
        self.assertPlan("pull_request", [])
        self.assertPlan("push", [])
        self.assertPlan("schedule", ["detection"], full=True, compare=True)
        self.harness.with_name("VPNDNSOverride.tla").write_text("new state machine")
        self.assertPlan("schedule", ["detection", "override"], full=True, compare=True)

    def test_manual_runs_and_unreadable_history_compare_both_models(self):
        for event, base in (("workflow_dispatch", "HEAD"), ("schedule", ""), ("schedule", "gone")):
            self.assertPlan(event, ["detection", "override"], base=base, full=True, compare=True)
        for event, base in (("push", "0" * 40), ("pull_request", "gone")):
            self.assertPlan(event, ["detection", "override"], base=base, compare=True)
        self.assertExits(check.ci_plan, "unknown-event", "")

    def test_trial_changes_select_their_model_without_starting_tlc_on_a_pr(self):
        trial = self.harness.with_name("VPNDNSOverrideProgress.tla")
        trial.write_text("changed proof")
        self.git("add", ".")
        self.assertPlan("pull_request", ["override"])
        self.assertPlan("schedule", ["override"], compare=True, full=True)
        self.harness.with_name("ci.py").write_text("changed result comparison")
        self.git("add", ".")
        self.assertPlan("push", ["detection", "override"])
        self.assertPlan("schedule", ["detection", "override"], compare=True, full=True)

    def test_unreadable_old_pins_cannot_skip_a_comparison(self):
        self.harness.write_text("TLX_VERSION = read_version()\n")
        self.git("commit", "-qam", "old pin format")
        self.harness.write_text(CHECK_PY.read_text())
        self.assertPlan("pull_request", ["detection", "override"], compare=True)


class ShardTests(Case):
    def test_shards_partition_every_tier(self):
        for spec in check.SPECS.values():
            for full in (frozenset(), frozenset({spec.name})):
                whole = names(check.select(spec=spec.name, full_specs=full, mutants=True))
                shards = [m["shard"] for m in check.matrix(spec.name, full=bool(full))["include"]]
                parts = [n for shard in shards
                         for n in names(check.select(spec=spec.name, shard=shard, full_specs=full, mutants=True))]
                self.assertEqual(sorted(parts), sorted(whole), (spec.name, full))
                self.assertEqual(len(parts), len(set(parts)), (spec.name, full))

    def test_orchestrator_shard_holds_its_check_and_mutants(self):
        got = names(check.select(spec="detection", shard="orchestrator", mutants=True))
        self.assertIn("safety-orchestrator", got)
        self.assertIn("orchestrator-prompts", got)
        for mutant in ("b3-failure-before-stop-dropped", "blinded-keeps-sweeps", "u5-wake-guesses-connected",
                       "orchestrator-before-files", "orchestrator-order-unchecked"):
            self.assertIn(mutant, got)
        rest = names(check.select(spec="detection", shard="rest", mutants=True))
        self.assertNotIn("safety-orchestrator", rest)
        self.assertNotIn("orchestrator-prompts", rest)
        self.assertIn("safety-core", rest)

    def test_override_full_tier_slowest_checks_run_alone(self):
        # TLC took about 40 and 75 minutes on liveness and helper-faults at full bounds, and a release
        # runner can be 1.5 times slower: together in one 180-minute job they timed out (decision 0057).
        full = frozenset({"override"})
        for shard, slow in (("liveness", ["override-liveness", "override-liveness-lost-reply"]),
                            ("helper-faults", ["override-helper-faults", "override-helper-faults-ipv4-flap"])):
            checks, _ = quietly(check.select, spec="override", shard=shard, full_specs=full, mutants=True)
            self.assertEqual([c.name for c, _ in checks], slow, shard)
        rest = names(check.select(spec="override", shard="rest", full_specs=full, mutants=True))
        self.assertIn("ov-no-per-query-failover", rest)
        self.assertFalse([name for name in rest if name.startswith(("override-liveness", "override-helper-faults"))])

    def test_large_searches_move_with_their_mutants_only_at_full_bounds(self):
        for spec, shard, cases in (
                ("detection", "helper-liveness", ["liveness-helper-outage", "retry-skips-unknown"]),
                ("detection", "helper-safety", ["safety-helper-outage"]),
                ("override", "relay-safety", ["override-safety-relay"])):
            with self.subTest(shard=shard):
                self.assertExits(check.select, spec=spec, shard=shard, mutants=True)
                default = names(check.select(spec=spec, shard="rest", mutants=True))
                self.assertTrue(set(cases) <= set(default), default)
                self.assertEqual(names(check.select(spec=spec, shard=shard, full_specs={spec}, mutants=True)),
                                 cases, "Move the long search and its linked mutants together so the full "
                                 "reference can check them independently (decision 0071).")

    def test_every_mutant_is_kept(self):
        full = frozenset(check.SPECS)
        self.assertEqual(sorted(names(check.select(full_specs=full, mutants=True))[len(check.CHECKS):]),
                         sorted(m.name for m in check.MUTANTS))

    def test_matrix_lists_every_shard_of_its_tier(self):
        self.assertEqual(check.matrix("detection"),
                         {"include": [{"spec": "detection", "shard": s} for s in ("rest", "orchestrator")]})
        self.assertEqual(check.matrix("detection", full=True),
                         {"include": [{"spec": "detection", "shard": s} for s in check.DETECTION.shards]})
        self.assertEqual(len(check.matrix("all", full=True)["include"]),
                         sum(len(s.shards) for s in check.SPECS.values()))

    def test_full_only_shard_holds_only_full_work(self):
        self.assertExits(check.select, spec="detection", shard="combined")
        self.assertEqual(names(check.select(spec="detection", shard="combined", full_specs={"detection"},
                                            mutants=True)), ["liveness-restart-helper-store-outage"])

    def test_reference_matrix_leaves_out_tlx_only_shards(self):
        full = check.matrix("all", full=True, reference=True)["include"]
        self.assertNotIn({"spec": "detection", "shard": "combined"}, full)
        self.assertEqual(check.matrix("all", reference=True), check.matrix("all"))

    def test_trials_supplement_every_shared_full_shard_and_never_run_on_checker_upgrades(self):
        for specs in (["detection"], ["override"], list(check.SPECS)):
            for full in (False, True):
                direct = check.matrix(",".join(specs), full=full, reference=True)["include"]
                trials = [{"spec": spec, "shard": "progress"} for spec in specs] if full else []
                self.assertCountEqual(check.reference_matrix(specs, full)["include"], direct + trials,
                                      "Keep all direct TLC searches. Add the separate progress trial only "
                                      "to each selected full tier (decision 0071).")

    def test_tlx_only_checks_say_why(self):
        for c in check.CHECKS:
            self.assertIn("tlx", c.engines, c.name)
            self.assertEqual(c.engines == check.TLX_ONLY, bool(c.why_tlx_only), c.name)

    def test_validate_passes(self):
        check.validate()


class FailClosedTests(Case):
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

    def test_full_only_shard_in_the_default_tier_is_refused(self):
        saved = check.CHECKS[:]
        try:
            # Default-tier work in a full-only shard would never run in CI: validate refuses it.
            check.CHECKS.append(check.Check("stray", check.BASE, invariants=["TypeOK"], shard="combined"))
            self.assertExits(check.validate)
        finally:
            check.CHECKS[:] = saved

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


WHY = {
    PlanTests: (
        "model-ci-plan",
        "Ordinary PRs and main pushes need tlx alone. Skipping the reference on a checker upgrade, a selected "
        "nightly model or a manual run would hide disagreement between the engines.",
        "docs/decisions/0070-tlx-on-pull-requests-and-main.md",
        "check ci_plan(), checker_pins_changed() and the outputs of check.py --ci-plan EVENT BASE in swift.yml"),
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
