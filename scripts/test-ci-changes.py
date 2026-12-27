#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for ci-changes.py: which Mac jobs a pull request runs, against a scratch git repository. test-check.py holds the
plan for each kind of code."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(__file__).resolve().with_name('ci-changes.py')
WHY = (
    'why: a change whose checks are wrongly skipped merges unverified\n'
    'see: docs/decisions/0067-ci-runs-what-a-change-needs.md; if the rule changed, change that record too')
NONE = ''
SEED = ['README.md', 'docs/a.md', 'Sources/Kit/Kit.swift', 'Sources/Kit/AGENTS.md', 'NOTICE', 'VERSION']


def git(root, *args):
    # No user or system configuration: a hook or a signing rule there must not reach this scratch repository.
    env = {**os.environ, 'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_CONFIG_SYSTEM': os.devnull}
    subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', *args], cwd=root, env=env,
                   check=True, capture_output=True)


def commit(root, *paths):
    for path in paths:
        (root / path).parent.mkdir(parents=True, exist_ok=True)
        with (root / path).open('a') as file:
            file.write(f'{path} changed\n')
    git(root, 'add', '-A')
    git(root, 'commit', '--allow-empty', '-m', 'change')


def main_moves_on(root):
    git(root, 'checkout', 'main')
    commit(root, 'Sources/Kit/Kit.swift')
    git(root, 'checkout', 'pr')
    commit(root, 'docs/a.md')


CASES = [
    ('Markdown at the root and under docs/', NONE, lambda r: commit(r, 'README.md', 'docs/a.md')),
    ('any file type under docs/', NONE, lambda r: commit(r, 'docs/experiments/run.swift', 'docs/data.json')),
    ('code merged to main since the branch started', NONE, main_moves_on),
    ('documentation and code', 'build tests simulator', lambda r: commit(r, 'README.md', 'Sources/Kit/Kit.swift')),
    ('Markdown inside a target', 'build tests simulator', lambda r: commit(r, 'Sources/Kit/AGENTS.md')),
    ('a workflow', 'build packaging tests simulator', lambda r: commit(r, '.github/workflows/swift.yml')),
    ('a file the bundle ships', 'build packaging', lambda r: commit(r, 'NOTICE')),
    ('a file with no extension', 'packaging', lambda r: commit(r, 'VERSION')),
    ('a directory that only starts like docs', 'build packaging tests simulator', lambda r: commit(r, 'docs-tool/run.py')),
    ('code moved into docs/', 'build tests simulator', lambda r: (git(r, 'mv', 'Sources/Kit/Kit.swift', 'docs/Kit.swift'), commit(r))),
    ('no changed file', 'build packaging tests simulator', lambda r: commit(r)),
]


def run(root, *args):
    return subprocess.run([sys.executable, str(script), *args], cwd=root, capture_output=True, text=True)


def expect(label, result, jobs):
    planned = dict(line.split('=', 1) for line in result.stdout.splitlines())
    running = ' '.join(job for job, checks in planned.items() if checks != 'none')
    assert result.returncode == 0 and list(planned) == ['build', 'packaging', 'tests', 'simulator'] and all(planned.values()) and running == jobs, (
        f'ci-changes.py, {label}: expected it to run {jobs or "no Mac job"}, got exit {result.returncode}\n'
        f'{result.stdout}{result.stderr}\nfix: correct `is_documentation` or `changed_files` here, or `plan` in check.py\n{WHY}')


for label, jobs, change in CASES:
    with tempfile.TemporaryDirectory(prefix='ci-changes-') as scratch:
        root = Path(scratch)
        git(root, 'init', '-b', 'main')
        commit(root, *SEED)
        git(root, 'checkout', '-b', 'pr')
        change(root)
        expect(label, run(root, 'main'), jobs)

with tempfile.TemporaryDirectory(prefix='ci-changes-') as scratch:
    root = Path(scratch)
    git(root, 'init', '-b', 'main')
    commit(root, *SEED)
    expect('no base', run(root), 'build packaging tests simulator')
    for args in (('gone',), ('',)):
        result = run(root, *args)
        assert result.returncode != 0 and not result.stdout, (
            f'ci-changes.py {args} answered instead of failing:\n{result.stdout}\n'
            f'fix: exit nonzero when the base cannot be read\n{WHY}')
print(f'PASS: ci-changes.py plans {len(CASES)} changes correctly and refuses a base it cannot read')
