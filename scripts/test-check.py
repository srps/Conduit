#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Tests for check.py: every check script is on its list and runs in CI, changes select the right checks, and a check
that fails, hangs or cannot start is reported as failed. Builds nothing."""
import contextlib
import importlib.util
import io
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
WHY = ('\nwhy: a check left off the list, or skipped by a wrong selection, lets a broken change through while the run '
       'says PASSED\nsee: docs/decisions/0064-one-list-of-checks.md; if the rule itself changed, change that record too')


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT / 'scripts' / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


check = load('check')
is_documentation = load('ci-changes').is_documentation
WORKFLOWS = {path.name: path.read_text() for path in (ROOT / '.github' / 'workflows').glob('*.yml')}
WORKFLOW = WORKFLOWS['swift.yml']


def selected(*files):
    with contextlib.redirect_stdout(io.StringIO()):
        return {item.name for item in check.select(list(files), is_documentation)[0]}


class RuleTest(unittest.TestCase):
    """Every failure says how to fix it and why the rule exists."""
    fix = ''

    def _formatMessage(self, message, standard):
        text = super()._formatMessage(message, standard)
        return text + ('' if '\nfix: ' in text else f'\nfix: {self.fix}') + ('' if WHY in text else WHY)


class Listed(RuleTest):
    fix = 'correct CHECKS in scripts/check.py: one entry per check, each with its own name'

    def test_every_check_script_is_listed(self):
        used = {word for item in check.CHECKS for command in item.commands for word in command}
        elsewhere = {'scripts/test-vpn-model-selection.py', 'scripts/test-vpn-model-engine.py'}
        scripts = {f'scripts/{path.name}' for pattern in ('check-*.*', 'test-*.*') for path in (ROOT / 'scripts').glob(pattern)}
        self.assertEqual(scripts - used - elsewhere, set(),
                         f'\nfix: add these to CHECKS in scripts/check.py, or to `elsewhere` here if another job runs them{WHY}')
        for path in elsewhere:
            self.assertIn(path, WORKFLOW, f'\nfix: run it in swift.yml, or list it in CHECKS{WHY}')

    def test_swift_yml_runs_every_job_once(self):
        runs = re.findall(r'scripts/check\.py --job (\S+)', WORKFLOW)
        jobs = [f'tests-{half}' for half in re.findall(r'half: (\S+)', WORKFLOW)] + [name for name in runs if '$' not in name]
        self.assertEqual(sorted(jobs), sorted(check.JOBS), f'\nfix: run each job of CHECKS once in swift.yml{WHY}')

    def test_names_and_paths_exist(self):
        names = [item.name for item in check.CHECKS]
        self.assertEqual(len(names), len(set(names)), 'two checks share a name, so one would overwrite the other\'s log')
        for item in check.CHECKS:
            for path in (*item.paths, *item.but_not):
                exists = (ROOT / path).is_dir() if path.endswith('/') else (ROOT / path).is_file()
                self.assertTrue(exists, f'{item.name} names {path}, which does not exist (a directory ends in /)'
                                        f'\nfix: correct the path in CHECKS{WHY}')

    def test_a_narrowed_check_judges_its_own_scripts(self):
        for item in check.CHECKS:
            for path in (word for command in item.commands for word in command if word.startswith('scripts/')):
                if item.paths:
                    self.assertTrue(check.judges(item, path),
                                    f'{item.name} runs {path} but does not run when it changes\nfix: add it to its paths{WHY}')


class Selection(RuleTest):
    fix = 'correct `paths` and `but_not` in CHECKS, or `select`, in scripts/check.py'
    always = {'event-catalogue', 'decisions', 'ci-verdict', 'ci-changes', 'check-list', 'appcast-notes'}
    here = {item.name for item in check.CHECKS if not item.ci_only and item.name != 'simulator-build'}

    def expect(self, names, *files):
        self.assertEqual(selected(*files), names, f'{files}\nfix: correct `paths` in CHECKS, or `select`{WHY}')

    def test_no_change_and_documentation_run_the_repository_checks(self):
        self.expect(self.always)
        self.expect(self.always, 'docs/events.md', 'README.md', 'docs/experiments/x/run.swift')

    def test_a_script_runs_its_own_check(self):
        self.expect(self.always | {'network-probe'}, 'scripts/probe-network.sh')
        self.expect(self.always | {'dev-bundle', 'install-helper-arguments'}, 'install-helper.sh')

    def test_a_check_that_needs_the_build_brings_it(self):
        self.expect(self.always | {'build', 'perf-gate'}, 'scripts/perf-gate.sh')

    def test_the_kernel_runs_the_tests_and_the_simulator(self):
        names = selected('Sources/ProxyKernel/Proxy/CONNECTHandler.swift')
        self.assertLessEqual({'build', 'kernel-imports', 'handler-isolation', 'tests-A-Q', 'tests-R-Z', 'perf-gate',
                              'simulator-scenarios', 'security-boundaries', 'resource-bounds'}, names, WHY)

    def test_the_app_runs_the_tests_but_not_the_simulator(self):
        names = selected('Sources/Conduit/Views/SettingsView.swift')
        self.assertLessEqual({'build', 'tests-A-Q', 'tests-R-Z'}, names, WHY)
        self.assertNotIn('simulator-scenarios', names)

    def test_nothing_the_simulator_links_is_excepted(self):
        package = (ROOT / 'Package.swift').read_text()
        for path in check.APPS:
            name = path.split('/')[1]
            self.assertRegex(package, rf'\.executableTarget\(\s*name: "{re.escape(name)}"',
                             f'{name} is not an executable target, so pm-sim can depend on it\nfix: take it out of APPS{WHY}')

    def test_an_unknown_file_runs_everything(self):
        self.expect(self.here, 'Makefile.new')
        self.expect(self.here, 'README.md', 'scripts/new-tool.sh')
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual({item.name for item in check.select(None, is_documentation)[0]}, self.here, WHY)

    def test_a_check_kept_for_ci_says_so(self):
        with contextlib.redirect_stdout(io.StringIO()):
            _, skipped = check.select(None, is_documentation)
        self.assertEqual({name for name, why in skipped.items() if why.startswith('CI only')},
                         {item.name for item in check.CHECKS if item.ci_only})


class Running(RuleTest):
    fix = 'correct `Runner`, `run_here` or `run_job` in scripts/check.py: every outcome but success is a failure, and nothing outlives the command'

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix='check-')
        self.addCleanup(scratch.cleanup)
        self.addCleanup(setattr, check, 'LOGS', check.LOGS)
        check.LOGS = Path(scratch.name)

    def run_checks(self, runner, *items):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            failed = runner(list(items))
        return failed, output.getvalue()

    def item(self, name, code, **options):
        return check.Check(name, options.pop('job', 'checks'), ((sys.executable, '-c', code),), **options)

    def test_failures_are_reported_and_the_rest_still_runs(self):
        bad = self.item('bad', 'print("FAIL why it broke"); raise SystemExit(3)')
        missing = check.Check('missing', 'checks', (('/nonexistent/tool',),))
        good = self.item('good', 'print("fine")')
        for runner in (check.run_here, lambda items: self.streamed(items)):
            failed, output = self.run_checks(runner, bad, missing, good)
            self.assertEqual(sorted(failed), ['bad', 'missing'], WHY)
            self.assertIn('PASS good', output)
        _, output = self.run_checks(check.run_here, bad)
        self.assertIn('FAIL why it broke', output, 'the failure must show without opening the log')

    def streamed(self, items):
        # run_job writes to stdout's byte buffer, which a StringIO lacks.
        text = io.TextIOWrapper(io.BytesIO(), write_through=True)
        with contextlib.redirect_stdout(text):
            failed = check.run_job(items)
        print(text.buffer.getvalue().decode())
        return failed

    def test_a_hung_check_and_its_children_are_stopped(self):
        hung = self.item('hung', 'import subprocess; subprocess.run(["sleep", "60"])', minutes=0.01)
        failed, output = self.run_checks(check.run_here, hung)
        self.assertEqual(failed, ['hung'])
        self.assertIn('stopped after', output)

    def test_the_products_are_found_before_a_test_run_takes_the_build_lock(self):
        tools, held = check.LOGS / 'tools', check.LOGS / 'held'
        tools.mkdir()
        (tools / 'xcrun').write_text(f'#!/bin/sh\n[ ! -e {held} ] || exit 9\necho {check.LOGS}\n')
        (tools / 'xcrun').chmod(0o755)
        holder = self.item('holder', f'import pathlib, time; pathlib.Path({str(held)!r}).touch(); time.sleep(0.5)', built=True)
        # Its first command gives the holder time to take the lock.
        user = check.Check('user', 'checks', (('sleep', '0.3'), ('test', '-d', '{bin}')), built=True)
        with unittest.mock.patch.dict(os.environ, {'PATH': f'{tools}:{os.environ["PATH"]}'}):
            failed, output = self.run_checks(check.run_here, holder, user)
        self.assertEqual(failed, [], output)

    def test_ctrl_c_and_termination_stop_the_running_checks_at_once(self):
        for number in (signal.SIGINT, signal.SIGTERM):
            with self.subTest(signal=number.name):
                self.interrupt(number)
                for log in check.LOGS.glob('*.log'):
                    log.unlink()

    def interrupt(self, number):
        program = f'''
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("check", {str(ROOT / "scripts" / "check.py")!r})
check = importlib.util.module_from_spec(spec); spec.loader.exec_module(check)
check.LOGS = pathlib.Path({str(check.LOGS)!r})
code = "print('up', flush=True); import time; time.sleep(30)"
check.run_here([check.Check(name, "checks", ((sys.executable, "-c", code),) * 2) for name in ("one", "two")])
'''
        process = subprocess.Popen([sys.executable, '-c', program], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        logs = [check.LOGS / 'one.log', check.LOGS / 'two.log']
        deadline = time.monotonic() + 20
        while not all(log.exists() and 'up' in log.read_text() for log in logs):
            self.assertLess(time.monotonic(), deadline, 'the checks did not start')
            time.sleep(0.02)
        started = time.monotonic()
        process.send_signal(number)
        try:
            _, errors = process.communicate(timeout=20)
        finally:
            process.kill()
            process.stderr.close()
        self.assertLess(time.monotonic() - started, 15, 'Ctrl-C waited for the checks to finish')
        self.assertIn('stopped', errors)
        self.assertEqual([log.read_text().splitlines().count('up') for log in logs], [1, 1], 'a check went on to its next command')

    def test_a_stopped_check_cleans_up_and_one_that_will_not_end_is_killed(self):
        cleaned = check.LOGS / 'cleaned'
        tidy = check.Check('tidy', 'checks', (('bash', '-c', f'trap "touch {cleaned}" EXIT; sleep 60 & wait'),), minutes=0.01)
        stubborn = check.Check('stubborn', 'checks', (('bash', '-c', 'trap "" TERM; while :; do sleep 0.1; done'),), minutes=0.01)
        with unittest.mock.patch.object(check, 'GRACE', 1):
            failed, _ = self.run_checks(check.run_here, tidy, stubborn)
        self.assertEqual(sorted(failed), ['stubborn', 'tidy'])
        self.assertTrue(cleaned.exists(), 'the check was killed before its cleanup ran')

    def test_a_failed_build_fails_what_needs_it(self):
        build = check.Check('build', 'build', ((sys.executable, '-c', 'raise SystemExit(1)'),))
        needs = self.item('needs', 'print("ran on stale products")', built=True)
        for runner in (check.run_here, self.streamed):
            failed, output = self.run_checks(runner, build, needs)
            self.assertEqual(failed, ['build', 'needs'], WHY)
            self.assertNotIn('ran on stale products', output)


if __name__ == '__main__':
    unittest.main()
