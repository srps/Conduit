#!/usr/bin/env python3
"""Tests for how formal/vpn-detection/check.py runs tlx and TLC and reads what they print.

Runs no real model checker: stand-in `tlx` and `java` scripts print canned output and exit
with a chosen status, so a verdict the output and the exit status do not both give, a
resource limit, a timeout or a difference between the engines fails instead of passing.
It also installs a stand-in tlx archive through the pinned-digest path, and refuses one
whose archive or binary digest is wrong.
"""
import contextlib
import hashlib
import importlib.util
import io
import os
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import time
import unittest
from pathlib import Path
from unittest import mock

CHECK_PY = Path(__file__).resolve().parent.parent / "formal" / "vpn-detection" / "check.py"
spec = importlib.util.spec_from_file_location("vpn_model_check_engine", CHECK_PY)
check = importlib.util.module_from_spec(spec)
sys.modules["vpn_model_check_engine"] = check
spec.loader.exec_module(check)

STATS = ("{g} states generated, {d} distinct states found, {left} states left on queue.\n"
         "The depth of the complete state graph search is {depth}.\n")


def stats(g=100, d=40, depth=7, left=0):
    return STATS.format(g=g, d=d, depth=depth, left=left)


PASS = ("Progress(3) at 2026-12-08 10:00:00: 1,000 states generated, 400 distinct states found, "
        "12 states left on queue.\nModel checking completed. No error has been found.\n" + stats())
TLX_TEMPORAL = "Error: Temporal property NoStuckUnknown was violated.\n\nError: The following behavior constitutes a counter-example:\n" + stats(left=3)
TLC_TEMPORAL = "Error: Temporal properties were violated.\n\nError: The following behavior constitutes a counter-example:\n" + stats(left=3)
INVARIANT = "Error: Invariant KeyAnswered is violated.\nError: The behavior up to this point is:\n" + stats(left=3)
RESOURCE = ("Error: The search stopped: the spill files would take more than -maxdisk 8192 MiB; "
            "give tlx more disk (-maxdisk) or memory (-maxmem)\n" + stats(left=851029))


def quietly(fn, *args, **kwargs):
    with contextlib.redirect_stdout(io.StringIO()) as out:
        result = fn(*args, **kwargs)
    return result, out.getvalue()


class OutcomeTests(unittest.TestCase):
    def test_pass_needs_the_message_exit_zero_and_an_empty_queue(self):
        self.assertEqual(check.outcome(PASS, 0), "pass")
        self.assertIsNone(check.outcome(PASS, 12))
        self.assertIsNone(check.outcome("Model checking completed. No error has been found.\n", 0))
        self.assertIsNone(check.outcome(PASS.replace(" 0 states left", " 5 states left"), 0))

    def test_final_statistics_not_a_progress_line(self):
        self.assertEqual(check.final_counts(PASS), (100, 40, 7, 0))
        self.assertEqual(check.final_counts("2,870,048 states generated, 680,926 distinct states found, "
                                            "0 states left on queue.\nThe depth of the complete state graph "
                                            "search is 56.\n"), (2870048, 680926, 56, 0))
        self.assertEqual(check.summary("nothing"), "no final statistics")

    def test_invariant_needs_exit_12(self):
        self.assertEqual(check.outcome(INVARIANT, 12), "KeyAnswered")
        self.assertIsNone(check.outcome(INVARIANT, 0))
        self.assertIsNone(check.outcome(INVARIANT, 255))

    def test_tlx_names_the_temporal_property_and_tlc_does_not(self):
        self.assertEqual(check.outcome(TLX_TEMPORAL, 13), "NoStuckUnknown")
        self.assertEqual(check.outcome(TLC_TEMPORAL, 13), "temporal")
        self.assertIsNone(check.outcome(TLX_TEMPORAL, 12))
        self.assertIsNone(check.outcome(TLC_TEMPORAL, 0))

    def test_tlx_names_every_temporal_property_one_behaviour_violates(self):
        two = TLX_TEMPORAL.replace("Temporal property NoStuckUnknown was violated",
                                   "Temporal properties FilesFollowVPN and VPNReconnects were violated")
        self.assertEqual(check.outcome(two, 13), "FilesFollowVPN, VPNReconnects")
        three = TLX_TEMPORAL.replace("Temporal property NoStuckUnknown was violated",
                                     "Temporal properties NoStuckUnknown, FilesFollowVPN and VPNReconnects were violated")
        self.assertEqual(check.outcome(three, 13), "NoStuckUnknown, FilesFollowVPN, VPNReconnects")
        self.assertIsNone(check.outcome(two, 12))
        self.assertTrue(check.caught("FilesFollowVPN, VPNReconnects", "VPNReconnects"))
        self.assertFalse(check.caught("FilesFollowVPN, VPNReconnects", "NoStuckUnknown"))
        self.assertIsNone(check.parity(run("tlx", two, 13), run("tlc", TLC_TEMPORAL, 13)))

    def test_deadlock_needs_exit_11(self):
        self.assertEqual(check.outcome("Error: Deadlock reached.\n", 11), "deadlock")
        self.assertIsNone(check.outcome("Error: Deadlock reached.\n", 0))

    def test_resource_parse_and_crash_give_no_verdict_and_say_why(self):
        self.assertIsNone(check.outcome(RESOURCE, 255))
        self.assertIn("resource", check.unfinished(RESOURCE, 255))
        self.assertIn("-maxdisk 8192 MiB", check.unfinished(RESOURCE, 255))
        parse = "VPNDetection.tla:1:1: syntax error\nError: Parsing or semantic analysis failed.\n"
        self.assertIsNone(check.outcome(parse, 150))
        self.assertIn("parse", check.unfinished(parse, 150))
        self.assertIn("signal 9", check.unfinished("", -9))
        self.assertIn("Java heap", check.unfinished("java.lang.OutOfMemoryError: Java heap space", 255))
        self.assertIn("Java heap", check.unfinished("Error: Java ran out of memory during liveness checking.", 1))
        self.assertIn("without the matching verdict", check.unfinished("", 0))
        self.assertIsNone(check.outcome("", 0))

    def test_caught(self):
        self.assertTrue(check.caught("NoStuckUnknown", "NoStuckUnknown"))
        self.assertTrue(check.caught("temporal", "NoStuckUnknown"))
        self.assertFalse(check.caught("FilesFollowVPN", "NoStuckUnknown"))
        self.assertFalse(check.caught("temporal", "KeyAnswered"))
        self.assertFalse(check.caught("pass", "KeyAnswered"))


def run(engine, output, code):
    return check.Run(engine, output, code, 1.0, Path("/nonexistent"))


class ParityTests(unittest.TestCase):
    def test_same_counts_agree(self):
        self.assertIsNone(check.parity(run("tlx", PASS, 0), run("tlc", PASS, 0)))

    def test_different_counts_disagree(self):
        other = PASS.replace("40 distinct", "41 distinct")
        self.assertIn("counts differ", check.parity(run("tlx", PASS, 0), run("tlc", other, 0)))
        deeper = PASS.replace("search is 7", "search is 8")
        self.assertIn("counts differ", check.parity(run("tlx", PASS, 0), run("tlc", deeper, 0)))

    def test_named_and_unnamed_temporal_agree(self):
        self.assertIsNone(check.parity(run("tlx", TLX_TEMPORAL, 13), run("tlc", TLC_TEMPORAL, 13)))

    def test_different_verdicts_disagree(self):
        self.assertIn("verdicts differ", check.parity(run("tlx", PASS, 0), run("tlc", INVARIANT, 12)))
        self.assertIn("verdicts differ", check.parity(run("tlx", INVARIANT, 12), run("tlc", TLC_TEMPORAL, 13)))

    def test_violation_counts_are_not_compared(self):
        # Several TLC workers stop wherever the first finds a violation.
        other = INVARIANT.replace("40 distinct", "55 distinct")
        self.assertIsNone(check.parity(run("tlx", INVARIANT, 12), run("tlc", other, 12)))


class PlatformTests(unittest.TestCase):
    def test_pinned_builds(self):
        self.assertEqual(check.tlx_build("Darwin", "arm64")[0][0], "aarch64-apple-darwin")
        self.assertEqual(check.tlx_build("Linux", "x86_64", "glibc")[0][0], "x86_64-unknown-linux-gnu")
        self.assertEqual(check.tlx_build("Linux", "amd64", "glibc")[0][0], "x86_64-unknown-linux-gnu")
        self.assertEqual(check.tlx_build("Linux", "aarch64", "glibc")[0][0], "aarch64-unknown-linux-gnu")

    def test_no_build_says_why(self):
        for system, machine, libc in (("Darwin", "x86_64", ""), ("Linux", "x86_64", ""),
                                      ("Windows", "AMD64", ""), ("Linux", "riscv64", "glibc")):
            build, why = check.tlx_build(system, machine, libc)
            self.assertIsNone(build)
            self.assertIn("no build", why)

    def test_auto_falls_back_to_tlc_and_says_so(self):
        with mock.patch.object(check, "tlx_build", return_value=(None, "tlx 0.2.1 has no build for Darwin x86_64")):
            engines, out = quietly(check.engines_for, "auto")
        self.assertEqual(engines, ["tlc"])
        self.assertIn("engine: TLC 1.7.4, because tlx 0.2.1 has no build for Darwin x86_64", out)
        with mock.patch.object(check, "tlx_build", return_value=(None, "no build")):
            with self.assertRaises(SystemExit):
                quietly(check.tlx_binary)

    def test_explicit_choices(self):
        self.assertEqual(check.engines_for("both"), ["tlx", "tlc"])
        self.assertEqual(check.engines_for("tlc"), ["tlc"])
        self.assertEqual(check.engines_for("tlx"), ["tlx"])


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vpn-model-engine-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)]))
        self.tools = self.tmp / "tools"
        self.tools.mkdir()
        self.target = "test-target"
        root = self.tmp / "release" / f"tlx-{self.target}-v{check.TLX_VERSION}"
        root.mkdir(parents=True)
        (root / "tlx").write_text("#!/bin/sh\necho stand-in tlx\n")
        self.binary_sha = sha(root / "tlx")
        self.archive = self.tmp / "release" / "tlx.tar.gz"
        with tarfile.open(self.archive, "w:gz") as tar:
            tar.add(root, arcname=root.name)
        self.archive_sha = sha(self.archive)

    def install(self, archive_sha=None, binary_sha=None):
        build = (self.target, archive_sha or self.archive_sha, binary_sha or self.binary_sha)
        with mock.patch.object(check, "TOOLS", self.tools), \
                mock.patch.object(check, "TLX_URL", self.archive.as_uri()), \
                mock.patch.object(check, "tlx_build", return_value=(build, None)):
            return quietly(check.tlx_binary)[0]

    def test_cold_install_verifies_and_reuses(self):
        binary = self.install()
        self.assertEqual(sha(binary), self.binary_sha)
        self.assertTrue(os.stat(binary).st_mode & stat.S_IXUSR)
        self.assertEqual(sorted(p.name for p in self.tools.iterdir()), [binary.parent.name])
        self.assertEqual(self.install(), binary)

    def test_changed_binary_is_fetched_again(self):
        binary = self.install()
        binary.write_text("#!/bin/sh\necho tampered\n")
        self.assertEqual(sha(self.install()), self.binary_sha)

    def test_wrong_archive_digest_is_refused_and_removed(self):
        with self.assertRaises(SystemExit) as raised:
            self.install(archive_sha="0" * 64)
        self.assertIn("checksum mismatch", str(raised.exception))
        self.assertEqual([p for p in self.tools.rglob("*") if p.is_file()], [])

    def test_wrong_binary_digest_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            self.install(binary_sha="0" * 64)
        self.assertIn("pinned", str(raised.exception))
        self.assertFalse(list(self.tools.rglob("tlx")))

    def test_archive_without_the_binary_is_refused(self):
        self.target = "other-target"
        with self.assertRaises(SystemExit) as raised:
            self.install()
        self.assertIn("no tlx-other-target", str(raised.exception))

    def test_unreachable_release_is_refused(self):
        with mock.patch.object(check, "TOOLS", self.tools), \
                mock.patch.object(check, "TLX_URL", (self.tmp / "missing.tar.gz").as_uri()), \
                mock.patch.object(check, "tlx_build", return_value=((self.target, "0" * 64, "0" * 64), None)):
            with self.assertRaises(SystemExit) as raised:
                quietly(check.tlx_binary)
        self.assertIn("could not fetch", str(raised.exception))


def stand_in(path, output, code, sleep=0):
    """A model checker that prints `output` and exits with `code`."""
    body = Path(str(path) + ".txt")
    body.write_text(output)
    path.write_text(textwrap.dedent(f"""\
        #!/bin/sh
        sleep {sleep}
        cat '{body}'
        exit {code}
        """))
    path.chmod(0o755)
    return path


class RunTests(unittest.TestCase):
    """verify() over stand-in engines: one line per engine, and a failure for anything but the
    expected verdict from every engine and, with two, the same counts."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="vpn-model-run-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)]))
        self.out = mock.patch.object(check, "OUT", self.tmp / "out")
        self.out.start()
        self.addCleanup(self.out.stop)
        (self.tmp / "bin").mkdir()

    def verify(self, tlx=None, tlc=None, expect="pass", timeout=0, budget=check.BUDGET):
        engines, tools = [], {}
        if tlx:
            engines.append("tlx")
            tools["tlx"] = stand_in(self.tmp / "bin" / "tlx", *tlx)
        if tlc:
            engines.append("tlc")
            stand_in(self.tmp / "bin" / "java", *tlc)
            tools["tlc"] = self.tmp / "tla2tools.jar"
        failures = []
        env = dict(os.environ, PATH=f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}")
        with mock.patch.dict(os.environ, env):
            search = check.Search("c", "M", {"M.tla": "---- MODULE M ----\n====\n", "M.cfg": "INIT Init\n"},
                                  expect, budget)
            _, out = quietly(check.verify, search, engines, tools, timeout, failures)
        return failures, out

    def test_both_pass_with_the_same_counts(self):
        failures, out = self.verify(tlx=(PASS, 0), tlc=(PASS, 0))
        self.assertEqual(failures, [])
        self.assertIn("ok   c: pass (100 generated, 40 distinct, depth 7, 0 s, tlx)", out)
        self.assertIn(", tlc)", out)
        self.assertTrue((self.tmp / "out" / "c" / "tlx.out").exists())
        self.assertTrue((self.tmp / "out" / "c" / "tlc.out").exists())

    def test_count_mismatch_fails(self):
        failures, out = self.verify(tlx=(PASS, 0), tlc=(PASS.replace("40 distinct", "39 distinct"), 0))
        self.assertEqual(failures, ["c"])
        self.assertIn("tlx and TLC disagree: counts differ", out)

    def test_one_engine_failing_fails(self):
        failures, out = self.verify(tlx=(PASS, 0), tlc=(INVARIANT, 12))
        self.assertEqual(failures, ["c"])
        self.assertIn("FAIL c: FAIL, KeyAnswered violated", out)

    def test_resource_limit_fails_and_says_so(self):
        failures, out = self.verify(tlx=(RESOURCE, 255))
        self.assertEqual(failures, ["c"])
        self.assertIn("tlx did not finish: a resource or system limit", out)
        self.assertIn("see ", out)

    def test_only_requested_tlc_runs_defer_liveness(self):
        for engine, final, expected in (("tlc", True, ["-lncheck", "final"]), ("tlc", False, []),
                                        ("tlx", True, []), ("tlx", False, [])):
            with self.subTest(engine=engine, final_liveness=final), mock.patch.object(subprocess, "Popen") as start:
                start.return_value.wait.return_value = 0
                check.run_engine(engine, "tool", self.tmp, "M", check.BUDGET, 0, final_liveness=final)
                command = start.call_args.args[0]
                options = [arg for arg in command if arg in ("-lncheck", "final")]
                self.assertEqual(options, expected, "Use -lncheck final only for TLC on a passing liveness "
                                 "search. Keep early checks for the historical bugs in decision 0057.")

    def test_interrupt_stops_checker_group_and_reaps_checker(self):
        for exited in (False, True):
            with self.subTest(group_already_exited=exited):
                process = mock.Mock(pid=1234)
                process.wait.side_effect = [KeyboardInterrupt(), -9]
                states = self.tmp / "states-tlx"
                states.mkdir()
                with mock.patch.object(subprocess, "Popen", return_value=process), mock.patch.object(
                        os, "killpg", side_effect=ProcessLookupError if exited else None) as kill_group:
                    with self.assertRaises(KeyboardInterrupt):
                        check.run_engine("tlx", "tlx", self.tmp, "M", check.BUDGET, 0)
                kill_group.assert_called_once_with(process.pid, check.signal.SIGKILL)
                self.assertEqual(process.wait.call_args_list, [mock.call(timeout=None), mock.call()])
                self.assertFalse(states.exists(), "Ctrl-C must release the interrupted run's spill directory")

    def test_timeout_fails_and_says_so(self):
        started = time.monotonic()
        failures, out = self.verify(tlx=(PASS, 0, 30), timeout=1)
        self.assertLess(time.monotonic() - started, 15, "the stalled checker was not killed")
        self.assertEqual(failures, ["c"])
        self.assertIn("timed out after 1 s", out)

    def test_mutant_caught_by_name_on_tlx_and_unnamed_on_tlc(self):
        failures, out = self.verify(tlx=(TLX_TEMPORAL, 13), tlc=(TLC_TEMPORAL, 13), expect="NoStuckUnknown")
        self.assertEqual(failures, [])
        self.assertEqual(out.count("NoStuckUnknown caught"), 2)

    def test_mutant_caught_by_another_property_fails(self):
        failures, out = self.verify(tlx=(TLX_TEMPORAL.replace("NoStuckUnknown", "FilesFollowVPN"), 13),
                                    expect="NoStuckUnknown")
        self.assertEqual(failures, ["c"])
        self.assertIn("NOT caught (FilesFollowVPN, exit 13)", out)

    def test_mutant_that_passes_fails(self):
        failures, out = self.verify(tlx=(PASS, 0), expect="KeyAnswered")
        self.assertEqual(failures, ["c"])
        self.assertIn("NOT caught (pass, exit 0)", out)

    def test_darwin_reads_hw_memsize_in_bytes(self):
        with mock.patch.object(sys, "platform", "darwin"), mock.patch.object(
                subprocess, "check_output", return_value=b"12884901888\n") as query:
            self.assertEqual(check.physical_memory_gib(), 12)
            query.assert_called_once_with(["/usr/sbin/sysctl", "-n", "hw.memsize"])

    def test_unavailable_memory_query_fails_before_launch(self):
        with mock.patch.object(check, "physical_memory_gib", side_effect=ValueError("invalid result")):
            with self.assertRaisesRegex(SystemExit, "unable to measure physical memory.*decision 0057"):
                check.preflight("combined", check.Budget(memory_gib=12))

    def test_combined_cleanup_uses_spill_filesystem_and_leaves_room_for_tools(self):
        budget = check.CHECK_NAMED["liveness-restart-helper-store-outage"].budget
        threshold = (budget.disk_gib + 1) * 2**30
        with mock.patch.object(check.shutil, "disk_usage") as usage:
            usage.return_value.free = threshold - 1
            self.assertFalse(check.combined_disk_ready(), "Leave one GiB for installing the tools before "
                             "the combined preflight checks the actual spill budget (decision 0071).")
            usage.assert_called_once_with(check.HERE)
            check.OUT.mkdir()
            usage.return_value.free = threshold
            self.assertTrue(check.combined_disk_ready(), "Skip costly SDK removal when the combined search "
                            "and its tools already fit (decision 0071).")
            usage.assert_called_with(check.OUT)
            usage.side_effect = OSError("no disk reading")
            with self.assertRaisesRegex(OSError, "no disk reading"):
                check.combined_disk_ready()

    def test_disk_script_only_requests_cleanup_for_a_low_space_linux_runner(self):
        # Exercise the actual shell guard in a fixture with no destructive command.
        script = CHECK_PY.parents[2] / "scripts/free-runner-disk.sh"
        guarded, separator, _ = script.read_text().partition("\nsudo rm ")
        self.assertTrue(separator, "Adapt this fixture to the SDK removal in free-runner-disk.sh so the "
                        "decision 0071 cleanup test can never remove real SDKs.")
        (self.tmp / "formal/vpn-detection").mkdir(parents=True)
        candidate = self.tmp / "scripts/free-runner-disk.sh"
        candidate.parent.mkdir()
        candidate.write_text(guarded + "\necho removing-sdks\n")
        for actions, system, decision, code, cleanup in (
                ("false", "Linux", "clean", 2, False), ("true", "Darwin", "clean", 2, False),
                ("true", "Linux", "skip", 0, False), ("true", "Linux", "clean", 0, True),
                ("true", "Linux", "unexpected", 1, False), ("true", "Linux", None, 3, False)):
            with self.subTest(actions=actions, system=system, decision=decision):
                stand_in(self.tmp / "bin/uname", system, 0)
                stand_in(self.tmp / "bin/python3", decision or "", 0 if decision else 3)
                env = dict(os.environ, GITHUB_ACTIONS=actions, PATH=f"{self.tmp / 'bin'}:{os.environ['PATH']}")
                result = subprocess.run(["bash", str(candidate)], env=env, text=True, capture_output=True)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual("removing-sdks" in result.stdout, cleanup, "Only an explicit low-space result "
                                 "on a GitHub Linux runner may trigger SDK removal (decision 0071).")

    def test_budget_too_large_for_the_machine_stops_first(self):
        with self.assertRaises(SystemExit) as raised:
            self.verify(tlx=(PASS, 0), budget=check.Budget(memory_gib=10**6))
        self.assertIn("needs 1000000 GiB of memory", str(raised.exception))


class CommandLineTests(unittest.TestCase):
    def test_tlx_only_check_on_tlc_alone_runs_nothing_and_fails(self):
        result = subprocess.run([sys.executable, str(CHECK_PY), "--engine", "tlc",
                                 "--only", "liveness-restart-helper-store-outage"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("runs nothing on tlc", result.stderr)


if __name__ == "__main__":
    unittest.main()
