#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the checks CI runs. CHECKS below is the one list of them: swift.yml runs it job by job (decision 0064).

    scripts/check.py                 # what the changes since origin/main need, uncommitted and untracked files included
    scripts/check.py --all           # every check
    scripts/check.py perf-gate ...   # these checks
    scripts/check.py --list          # what would run, and why the rest would not
    scripts/check.py --job build     # one swift.yml job, in order, with all output
    scripts/check.py --job packaging --only updater    # the part of it that ci-changes.py planned (decision 0067)

A changed file that no check names runs everything. Logs are in .build/checks/. Nothing here installs, quits or
replaces an app, or needs sudo.
"""
import argparse
import importlib.util
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent.parent
LOGS = ROOT / '.build' / 'checks'
RECORD = 'docs/decisions/0064-one-list-of-checks.md'
WORKERS = 6
FAILED_LINES = 60
GRACE = 10  # Seconds a stopped check has to clean up.
UNNEEDED = 'no change it judges'
# A compiler or XCTest error (`file:line: error:`), a failed check script, a failed pm-sim assertion.
ERROR = re.compile(r'\S+:\d+: (fatal )?error: |FAIL|\s*\[FAIL\]')

PACKAGE = ('Package.swift', 'Package.resolved')
SWIFT = ('Sources/', 'Tests/', *PACKAGE)
KERNEL = ('Sources/ProxyKernel/', 'Sources/ConduitShared/', 'Sources/RuntimeEvents/', *PACKAGE)
# What the updater links: its own target and all it depends on.
UPDATER = ('Sources/ConduitUpdater/', 'Sources/PlatformMac/', 'Sources/HelperSupport/', *KERNEL)
# What the command-line tools can link: every target but the executables they are not.
APPS = ('Sources/Conduit/', 'Sources/ConduitDaemon/', 'Sources/ConduitHelper/', 'Sources/ConduitUpdater/',
        'Sources/pm-tunnel/', 'Sources/pmctl/', 'Sources/pm-vpn-check/', 'Sources/pm-auth-check/', 'Sources/pm-tls-check/')

# What ConduitTests does not link: a change to one of these alone cannot change a unit test's result.
UNTESTED = ('Sources/ConduitHelper/', 'Sources/ConduitUpdater/', 'Sources/pm-auth-check/', 'Sources/pm-dns/',
            'Sources/pm-proxy/', 'Sources/pm-sim/', 'Sources/pm-tls-check/', 'Sources/pm-tunnel/', 'Sources/pmctl/')
# A change to how CI runs or picks checks is judged by running them all there.
CI_ITSELF = ('.github/', 'scripts/check.py', 'scripts/ci-changes.py', 'scripts/ci-verdict.py', 'scripts/saved-build.py',
             'scripts/xctest-shard.py')


class Check(NamedTuple):
    name: str
    job: str
    commands: tuple          # {bin}: the build products. {logs}: LOGS.
    paths: tuple = ()        # The files and directories/ it judges. Empty: it runs on every change.
    but_not: tuple = ()      # Exceptions to `paths`.
    built: bool = False      # Reads or runs what `build` produced.
    alone: bool = False      # Measures time or the machine, so nothing runs beside it.
    minutes: int = 10
    ci_only: str = ''        # Why it does not run here unless it is named.


def script(name, *arguments):
    shell = {'.py': 'python3', '.sh': 'bash'}[Path(name).suffix]
    return (shell, f'scripts/{name}', *arguments)


def sim(*scenarios):
    return tuple(('{bin}/pm-sim', scenario) for scenario in scenarios)


def tool(name, job, *commands, **options):
    """A check of the built command-line tools."""
    return Check(name, job, commands, paths=options.pop('paths', ('Sources/', *PACKAGE)), but_not=APPS, built=True, **options)


def tests(job, *patterns):
    return Check(job, job, (('xcrun', 'swift', 'test', '-v', *patterns),), paths=SWIFT, but_not=UNTESTED, minutes=40)


# The first letters of the test classes in the first two parts, chosen to take about as long as the rest.
PARTS = (r'^ConduitTests\.[A-CV-Z]', r'^ConduitTests\.[D-Q]')
CHECKS = [
    # checks: only reads the repository.
    Check('event-catalogue', 'checks', (script('check-event-catalogue.py'), script('test-event-catalogue.py'))),
    Check('decisions', 'checks', (script('check-decisions.py', '--require-history'), script('test-decisions.py'))),
    Check('model-drift', 'checks', (script('test-model-drift.py'), script('check-model-drift.py'))),
    Check('ci-verdict', 'checks', (script('test-ci-verdict.py'),)),
    Check('ci-changes', 'checks', (script('test-ci-changes.py'),)),
    Check('saved-build', 'checks', (script('test-saved-build.py'),)),
    Check('xctest-shard', 'checks', (script('test-xctest-shard.py'),)),
    Check('check-list', 'checks', (script('test-check.py'),)),
    Check('appcast-notes', 'checks', (script('test-appcast-notes.py'),)),

    # build: the clean, logged build with the checks that read it. It never starts from a saved build (decision 0068).
    Check('build', 'build', (('xcrun', 'swift', 'build', '-v'),), paths=SWIFT, minutes=30),
    Check('kernel-imports', 'build', (script('check-kernel-imports.py'), script('test-kernel-imports.py')),
          paths=(*KERNEL, 'scripts/check-kernel-imports.py', 'scripts/test-kernel-imports.py'), built=True,
          minutes=40),  # Half a minute of work, but here it can wait for the build lock a test run holds.
    Check('license-notices', 'build', (script('check-third-party-notices.py'), script('test-third-party-notices.py')),
          paths=(*PACKAGE, 'NOTICE', 'Resources/ThirdPartyLicenses/', 'bundle-app.sh',
                 'scripts/check-third-party-notices.py', 'scripts/test-third-party-notices.py'), built=True),
    Check('handler-isolation', 'build',
          (script('check-handler-isolation.py', '--build-log', '{logs}/build.log'), script('test-handler-isolation.py')),
          paths=(*KERNEL, 'scripts/check-handler-isolation.py', 'scripts/test-handler-isolation.py'), built=True),
    Check('kerberos-worker', 'build', (script('test-kerberos-worker.py', '{bin}/Conduit', '{bin}/ConduitDaemon'),),
          paths=('Sources/', *PACKAGE, 'scripts/test-kerberos-worker.py'), built=True),

    # packaging: the app's entry, bundle, updater, helper installers and scripts. What needs a build here makes its own.
    Check('app-entry', 'packaging', (script('test-app-entry.py'),),
          paths=('Sources/Conduit/App/', 'scripts/test-app-entry.py', 'scripts/app-entry-fixtures/'), minutes=15),
    Check('install-helper-arguments', 'packaging', (script('test-install-helper-args.sh'),),
          paths=('install-helper.sh', 'scripts/test-install-helper-args.sh')),
    Check('uninstall-helper-arguments', 'packaging', (script('test-uninstall-helper-args.sh'),),
          paths=('uninstall-helper.sh', 'scripts/test-uninstall-helper-args.sh')),
    Check('network-probe', 'packaging', (script('test-probe-network.sh'),),
          paths=('scripts/probe-network.sh', 'scripts/test-probe-network.sh')),
    Check('trusted-network-validation', 'packaging', (script('test-validate-trusted-network.sh'),),
          paths=('scripts/validate-trusted-network.sh', 'scripts/trusted-network-evidence.py',
                 'scripts/test-validate-trusted-network.sh')),
    Check('dev-bundle', 'packaging', (script('test-dev-bundle.sh'),),
          paths=('bundle-app.sh', 'install-helper.sh', 'uninstall-helper.sh', 'VERSION', 'LICENSE', 'NOTICE', 'Resources/',
                 'scripts/package-release.sh', 'scripts/test-dev-bundle.sh')),
    Check('bundle-version-order', 'packaging', (('zsh', 'scripts/test-bundle-version-order.sh'),),
          paths=(*PACKAGE, 'bundle-app.sh', 'VERSION', 'scripts/test-bundle-version-order.sh'), built=True),
    Check('signing-identity', 'packaging', (script('test-create-signing-identity.sh'),),
          paths=('scripts/create-signing-identity.sh', 'scripts/test-create-signing-identity.sh')),
    Check('updater', 'packaging', (('zsh', 'scripts/test-updater-e2e.sh'),),
          paths=(*UPDATER, 'bundle-app.sh', 'scripts/test-updater-e2e.sh',
                 'scripts/ed25519-keygen.swift'), built=True),
    Check('updater-signed', 'packaging', (('zsh', 'scripts/test-updater-e2e.sh', '--signed'),),
          paths=(*UPDATER, 'Resources/ConduitUpdater.entitlements', 'bundle-app.sh',
                 'scripts/test-updater-e2e.sh', 'scripts/ed25519-keygen.swift'), built=True,
          ci_only='it adds a temporary keychain to your keychain search list while it runs'),
    Check('release-identity', 'packaging', (script('test-create-release-identity.sh'),),
          paths=('scripts/create-release-identity.sh', 'scripts/test-create-release-identity.sh',
                 'scripts/ed25519-keygen.swift', 'scripts/ed25519-public.swift', 'scripts/ed25519-verify.swift')),

    # build-tests: CI builds ConduitTests once and hands the bundle to tests-1..3 (decision 0069).
    Check('build-tests', 'build-tests',
          (('xcrun', 'swift', 'build', '--build-tests'), script('xctest-shard.py', 'pack', '.build/test-bundle.tar')),
          paths=(*SWIFT, 'scripts/xctest-shard.py'), but_not=UNTESTED, minutes=30),

    # tests: ConduitTests in parts. The last skips what the others select, so every test runs in exactly one of them.
    tests('tests-1', '--filter', PARTS[0]),
    tests('tests-2', '--filter', PARTS[1]),
    tests('tests-3', '--skip', PARTS[0], '--skip', PARTS[1]),

    # simulator: the command-line tools end to end.
    Check('simulator-build', 'simulator', (('xcrun', 'swift', 'build'),), paths=SWIFT, minutes=30),
    Check('pmctl-destinations', 'simulator', (script('test-pmctl-destinations.py', '{bin}/pmctl'),),
          paths=('Sources/pmctl/', 'Sources/ConduitShared/', *PACKAGE, 'scripts/test-pmctl-destinations.py'), built=True),
    Check('daemon-control', 'simulator', (script('test-daemon-control.py', '{bin}/ConduitDaemon', '{bin}/pmctl'),),
          paths=('Sources/', *PACKAGE, 'scripts/test-daemon-control.py'), built=True,
          but_not=tuple(app for app in APPS if app not in ('Sources/ConduitDaemon/', 'Sources/pmctl/'))),
    tool('security-boundaries', 'simulator',
         *sim('observable-target-redaction', 'security-boundaries', 'gateway-probe-blocklist', 'connect-early-direct',
              'connect-early-upstream', 'server-first-connect', 'server-first-socks5'),
         script('test-observable-target-redaction.py', '{bin}/pm-proxy'),
         script('test-security-boundaries.py', '{bin}/pm-proxy'),
         paths=('Sources/', *PACKAGE, 'scripts/test-observable-target-redaction.py', 'scripts/test-security-boundaries.py')),
    tool('perf-gate', 'simulator', script('perf-gate.sh'), alone=True, paths=('Sources/', *PACKAGE, 'scripts/perf-gate.sh')),
    # Its closed connections hold thousands of ephemeral ports for 30 seconds, which checks beside it would compete for.
    tool('memory-growth', 'simulator', *sim('memory-growth'), alone=True),
    tool('simulator-scenarios', 'simulator', script('test-sim-outcomes.py', '{bin}/pm-sim'), *sim('all'),
         paths=('Sources/', *PACKAGE, 'scripts/test-sim-outcomes.py')),
    tool('http-wire-target', 'simulator', script('test-http-wire-target.py', '{bin}/pm-proxy'),
         paths=('Sources/', *PACKAGE, 'scripts/test-http-wire-target.py')),
    tool('forced-routing', 'simulator', *sim('forced-proxy-precedence', 'pac-unsupported-only', 'strict-direct-reachable')),
    tool('resource-bounds', 'simulator', *sim('shared-inbound-budget', 'pac-fetch-bounds', 'bounded-writers'),
         # One cooperative thread: an auth handshake that blocks it stalls the scenario on any machine.
         ('env', 'LIBDISPATCH_COOPERATIVE_POOL_STRICT=1', '{bin}/pm-sim', 'ntlm-credential-cache'),
         script('test-dns-shutdown.py', '{bin}/pm-dns'), script('test-status-stream.py', '{bin}/pm-proxy'),
         paths=('Sources/', *PACKAGE, 'scripts/test-dns-shutdown.py', 'scripts/test-status-stream.py')),
]
JOBS = tuple(dict.fromkeys(check.job for check in CHECKS))
BUILDS = ('build', 'simulator-build', 'build-tests')
CI_ONLY_BUILDS = ('simulator-build', 'build-tests')


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem.replace('-', '_'), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def touches(path, places):
    return any(path.startswith(place) if place.endswith('/') else path == place for place in places)


def judges(check, path):
    return touches(path, check.paths) and not touches(path, check.but_not)


def select(files, is_documentation):
    """The checks these changed files need, and why the others do not run. `None` files means every check."""
    code = [path for path in files or () if not is_documentation(path)]
    known = [path for path in code if any(touches(path, check.paths) for check in CHECKS)
             or path.startswith(('.github/', 'formal/')) or path in REPOSITORY_SCRIPTS]
    unknown = [path for path in code if path not in known]
    everything = files is None or bool(unknown)
    if unknown:
        print(f'{unknown[0]} is named by no check, so everything runs')
    chosen, skipped = [], {}
    for check in CHECKS:
        if check.ci_only:
            skipped[check.name] = f'CI only: {check.ci_only}. To run it here, name it'
        elif everything or not check.paths or any(judges(check, path) for path in code):
            chosen.append(check)
        else:
            skipped[check.name] = UNNEEDED
    return with_build(chosen), skipped


# The scripts of the `checks` job, which always runs.
REPOSITORY_SCRIPTS = {argument for check in CHECKS if not check.paths for command in check.commands
                      for argument in command if argument.startswith('scripts/')} | {
    'scripts/ci-verdict.py', 'scripts/ci-changes.py', 'scripts/check.py', 'scripts/saved-build.py',
    'scripts/xctest-shard.py', 'scripts/appcast-notes.py',
    'scripts/test-vpn-model-selection.py', 'scripts/test-vpn-model-engine.py'}


def plan(files, is_documentation):
    """What CI runs for these changed files: job -> the names of its checks. `None`, or no file, means every check."""
    if not files or any(touches(path, CI_ITSELF) for path in files):
        files = None
    names = {check.name for check in select(files, is_documentation)[0]}
    code = [path for path in files or () if not is_documentation(path)]
    everything = files is None or names >= {check.name for check in CHECKS if not check.ci_only and check.name not in CI_ONLY_BUILDS}
    jobs = {}
    for job in JOBS:
        chosen = [check for check in CHECKS if check.job == job and (
            everything or not check.paths or any(judges(check, path) for path in code))]
        if any(check.built for check in chosen):
            chosen = [check for check in CHECKS if check in chosen or (check.job == job and check.name in BUILDS)]
        elif all(check.name == 'simulator-build' for check in chosen):
            chosen = []  # It only serves the job's other checks; the `build` job judges the build.
        jobs[job] = [check.name for check in chosen]
    return jobs


def with_build(chosen):
    """One build serves every chosen check here; CI's simulator and build-tests jobs make their own."""
    names = {check.name for check in chosen}
    needs = any(check.built or check.name in BUILDS or check.job.startswith('tests') for check in chosen)
    return [check for check in CHECKS if (check.name in names and check.name not in CI_ONLY_BUILDS)
            or (check.name == 'build' and needs)]


def changed_files():
    def git(*arguments):
        result = subprocess.run(['git', *arguments], cwd=ROOT, capture_output=True, text=True)
        if result.returncode != 0:
            sys.exit(f'FAIL git {" ".join(arguments)}: {result.stderr.strip()}\n'
                     'fix: `git fetch origin main`, or run scripts/check.py --all\n'
                     f'why: without the changed files this cannot tell which checks to run\nsee: {RECORD}')
        return result.stdout
    base = git('merge-base', 'origin/main', 'HEAD').strip()
    # The working tree against the base: commits, staged and unstaged edits. Untracked files are listed apart.
    listed = git('diff', '--name-only', '--no-renames', '-z', base) + git('ls-files', '--others', '--exclude-standard', '-z')
    return sorted({path for path in listed.split('\0') if path})


class Runner:
    def __init__(self, stream):
        self.stream = stream
        self.fresh = not (ROOT / '.build' / 'debug').exists()
        self.bin = None
        self.processes = set()
        self.stopped = False
        self.lock = threading.Lock()
        self.environment = {**os.environ, 'SWIFTNIO_STRICT': '1'}
        xcode = '/Applications/Xcode.app/Contents/Developer'
        if 'DEVELOPER_DIR' not in os.environ and Path(xcode).is_dir():
            self.environment['DEVELOPER_DIR'] = xcode

    def command(self, check, words):
        if check.name == 'handler-isolation' and '--build-log' in words and not (self.stream or self.fresh):
            words = words[:words.index('--build-log')]
        if check.name == 'build' and not self.stream:
            words = (*words, '--build-tests')
        if check.job.startswith('tests') and self.stream and os.environ.get('CONDUIT_TEST_BUNDLE'):
            # CI built ConduitTests.xctest once in `build-tests`; run this shard directly through xctest.
            return [sys.executable, str(ROOT / 'scripts' / 'xctest-shard.py'), 'run',
                    os.environ['CONDUIT_TEST_BUNDLE'], *words[4:]]
        if check.job.startswith('tests') and not self.stream:
            # `build` built them. The lock guards builds, and would run the two halves one after the other.
            words = (*words[:3], '--skip-build', '--ignore-lock', *words[3:])
        if any('{bin}' in word for word in words):
            self.find_products()
        return [word.replace('{bin}', self.bin or '').replace('{logs}', str(LOGS)) for word in words]

    def find_products(self):
        if self.bin is None:
            self.bin = subprocess.run(['xcrun', 'swift', 'build', '--show-bin-path'], cwd=ROOT, env=self.environment,
                                      check=True, capture_output=True, text=True).stdout.strip()

    def run(self, check):
        """Run the check's commands in order until one fails. Returns (problem or '', seconds)."""
        started = time.monotonic()
        problem = ''
        with (LOGS / f'{check.name}.log').open('wb', buffering=0) as log:
            for words in check.commands:
                if self.stopped:
                    problem = 'stopped'
                    break
                try:
                    problem = self.execute(self.command(check, words), log, started + check.minutes * 60, check)
                except (OSError, subprocess.CalledProcessError) as error:
                    problem = f'could not start: {error}'
                if problem:
                    log.write(f'\n{check.name}: {problem}\n'.encode())
                    break
        return problem, time.monotonic() - started

    def execute(self, words, log, deadline, check):
        process = subprocess.Popen(words, cwd=ROOT, env=self.environment, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
        with self.lock:
            self.processes.add(process)
            if self.stopped:
                self.stop(process)
        expired = threading.Event()
        timer = threading.Timer(max(0, deadline - time.monotonic()), lambda: (expired.set(), self.stop(process)))
        timer.start()
        try:
            with process.stdout:
                for line in process.stdout:
                    log.write(line)
                    if self.stream:
                        sys.stdout.buffer.write(line)
                        sys.stdout.buffer.flush()
            status = process.wait()
        finally:
            timer.cancel()
            with self.lock:
                self.processes.discard(process)
        if expired.is_set():
            return f'stopped after {check.minutes} minutes: {" ".join(words)}'
        return f'exit {status}: {" ".join(words)}' if status else ''

    @staticmethod
    def stop(process):
        """Ask the check and its children to end, so a script's cleanup runs, then kill what is left."""
        def end():
            deadline = time.monotonic() + GRACE
            try:
                os.killpg(process.pid, signal.SIGTERM)
                while time.monotonic() < deadline:
                    time.sleep(0.1)
                    os.killpg(process.pid, 0)
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass  # Nothing is left. macOS answers EPERM for a group that is only zombies.
        # Not a daemon: the command waits for it, so nothing outlives the command.
        threading.Thread(target=end).start()

    def stop_all(self):
        with self.lock:
            self.stopped = True
            for process in self.processes:
                self.stop(process)


def report(check, problem, seconds):
    print(f'{"FAIL" if problem else "PASS"} {check.name} ({seconds:.0f} s)' + (f': {problem}' if problem else ''), flush=True)


def explain(check):
    """The errors in a failed check's log, then its last lines."""
    log = LOGS / f'{check.name}.log'
    lines = log.read_text(errors='replace').splitlines()
    tail = lines[-FAILED_LINES:]
    errors = [line for line in lines[:-FAILED_LINES] if ERROR.match(line)][:FAILED_LINES]
    print(f'\n===== {check.name}: {log}')
    print('\n'.join([*errors, '...', *tail] if errors else tail))
    print(f'rerun: scripts/check.py {check.name}')


def explain_all(checks, failed):
    for check in checks:
        if check.name in failed and (LOGS / f'{check.name}.log').exists():
            explain(check)


def run_job(checks):
    """One CI job: in order, with all output. A failed check does not hide the next one's result, unless it built it."""
    runner, failed = Runner(stream=True), []
    for check in checks:
        print(f'::group::{check.name}', flush=True)
        broken = next((name for name in BUILDS if name in failed), None)
        problem, seconds = (f'not run, because {broken} failed', 0) if check.built and broken else runner.run(check)
        print('::endgroup::')
        report(check, problem, seconds)
        if problem:
            failed.append(check.name)
    explain_all(checks, failed)
    return failed


def run_here(checks):
    """Everything that needs no build beside the build, then what needs it, then what must run alone."""
    runner, failed = Runner(stream=False), []
    # Being terminated stops the checks too. A shell's background job starts with Ctrl-C ignored, so set both.
    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.default_int_handler)
    if shutil.which('caffeinate'):
        # An idle Mac on battery sleeps mid-run, and tests then fail on their deadlines. This ends with the command.
        subprocess.Popen(['caffeinate', '-i', '-w', str(os.getpid())], stdin=subprocess.DEVNULL, start_new_session=True)
    needs_build = [check for check in checks if check.built or check.job.startswith('tests')]
    first = [check for check in checks if check not in needs_build]
    beside = [check for check in needs_build if not check.alone]
    alone = [check for check in needs_build if check.alone]

    def one(check):
        problem, seconds = runner.run(check)
        report(check, problem, seconds)
        if problem:
            failed.append(check.name)

    for group, workers in ((first, WORKERS), (beside, WORKERS), (alone, 1)):
        if 'build' in failed:
            for check in group:
                report(check, 'not run, because build failed', 0)
                failed.append(check.name)
            continue
        if group is beside and group:
            # Now, because this waits for the build lock, which a test run in the group would hold until it ends.
            runner.find_products()
        with ThreadPoolExecutor(workers) as pool:
            try:
                list(pool.map(one, group))
            except KeyboardInterrupt:
                # Before the pool closes: closing waits for the checks, which run in sessions Ctrl-C does not reach.
                runner.stop_all()
                pool.shutdown(wait=False, cancel_futures=True)
                sys.exit('stopped')
    explain_all(checks, failed)
    return failed


def note_models(files):
    """CI checks a changed VPN model in jobs of their own; say when this changes one."""
    model = load(ROOT / 'formal' / 'vpn-detection' / 'check.py')
    touched = model.models_for(files or ())
    if touched:
        spec = f' --spec {touched[0]}' if len(touched) == 1 else ''
        print(f'NOTE CI runs the {" and ".join(touched)} VPN checks separately.\n'
              f'     Run locally with python3 formal/vpn-detection/check.py --engine tlx --mutants{spec}')


def main():
    parser = argparse.ArgumentParser(description='Run the checks CI runs: by default, those the changes since origin/main need.')
    parser.add_argument('names', nargs='*', metavar='CHECK')
    parser.add_argument('--all', action='store_true', help='every check, whatever changed')
    parser.add_argument('--job', choices=JOBS, help='one swift.yml job, in order, with all output')
    parser.add_argument('--only', metavar='CHECKS', help='with --job, just these of its checks, separated by commas')
    parser.add_argument('--list', action='store_true', help='say what would run, and run nothing')
    options = parser.parse_args()
    if sum((bool(options.names), options.all, bool(options.job))) > 1:
        parser.error('give check names, --all or --job, not two of them')
    if options.only is not None and not options.job:
        parser.error('--only needs --job')
    by_name = {check.name: check for check in CHECKS}
    unknown = [name for name in options.names if name not in by_name]
    if unknown:
        parser.error(f'no check {unknown[0]!r}; the checks are {", ".join(by_name)}')

    files, skipped = None, {}
    if options.job:
        checks = [check for check in CHECKS if check.job == options.job]
        if options.only is not None:
            wanted = set(options.only.split(','))
            stray = wanted - {check.name for check in checks}
            if stray:
                parser.error(f'the {options.job} job has no check {", ".join(map(repr, sorted(stray)))}')
            checks = [check for check in checks if check.name in wanted]
    elif options.names:
        checks = with_build([by_name[name] for name in options.names])
    else:
        files = None if options.all else changed_files()
        checks, skipped = select(files, load(ROOT / 'scripts' / 'ci-changes.py').is_documentation)
    if options.list:
        for check in checks:
            print(f'run  {check.name}')
    unneeded = [name for name, why in skipped.items() if why == UNNEEDED]
    for name, why in skipped.items():
        if options.list or why != UNNEEDED:
            print(f'skip {name}: {why}')
    if unneeded and not options.list:
        print(f'skip {len(unneeded)} checks that judge nothing this changes (--list names them, --all runs them)')
    if files:
        note_models(files)
    if options.list:
        return
    LOGS.mkdir(parents=True, exist_ok=True)
    failed = (run_job if options.job else run_here)(checks)
    if failed:
        sys.exit(f'\nFAILED {len(failed)} of {len(checks)}: {", ".join(failed)}')
    print(f'\nPASSED {len(checks)} checks')


if __name__ == '__main__':
    main()
