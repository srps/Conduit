#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for ci-changes.py: which pull requests skip the Mac jobs, run against a scratch git repository."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(__file__).resolve().with_name('ci-changes.py')
WHY = (
    'why: a change wrongly called documentation merges without a build or a test\n'
    'see: docs/decisions/0063-documentation-skips-the-mac-jobs.md; if the rule changed, change that record too')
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
    ('Markdown at the root and under docs/', 'false', lambda r: commit(r, 'README.md', 'docs/a.md')),
    ('any file type under docs/', 'false', lambda r: commit(r, 'docs/experiments/run.swift', 'docs/data.json')),
    ('code merged to main since the branch started', 'false', main_moves_on),
    ('documentation and code', 'true', lambda r: commit(r, 'README.md', 'Sources/Kit/Kit.swift')),
    ('Markdown inside a target', 'true', lambda r: commit(r, 'Sources/Kit/AGENTS.md')),
    ('a workflow', 'true', lambda r: commit(r, '.github/workflows/swift.yml')),
    ('a file the bundle ships', 'true', lambda r: commit(r, 'NOTICE')),
    ('a file with no extension', 'true', lambda r: commit(r, 'VERSION')),
    ('a directory that only starts like docs', 'true', lambda r: commit(r, 'docs-tool/run.py')),
    ('code moved into docs/', 'true', lambda r: (git(r, 'mv', 'Sources/Kit/Kit.swift', 'docs/Kit.swift'), commit(r))),
    ('no changed file', 'true', lambda r: commit(r)),
]


def run(root, *args):
    return subprocess.run([sys.executable, str(script), *args], cwd=root, capture_output=True, text=True)


def expect(label, result, mac):
    assert result.returncode == 0 and result.stdout == f'mac={mac}\n', (
        f'ci-changes.py, {label}: expected mac={mac}, got exit {result.returncode}\n{result.stdout}{result.stderr}\n'
        f'fix: correct `is_documentation` or `changed_files`\n{WHY}')


for label, mac, change in CASES:
    with tempfile.TemporaryDirectory(prefix='ci-changes-') as scratch:
        root = Path(scratch)
        git(root, 'init', '-b', 'main')
        commit(root, *SEED)
        git(root, 'checkout', '-b', 'pr')
        change(root)
        expect(label, run(root, 'main'), mac)

with tempfile.TemporaryDirectory(prefix='ci-changes-') as scratch:
    root = Path(scratch)
    git(root, 'init', '-b', 'main')
    commit(root, *SEED)
    expect('no base', run(root), 'true')
    for args in (('gone',), ('',)):
        result = run(root, *args)
        assert result.returncode != 0 and 'mac=' not in result.stdout, (
            f'ci-changes.py {args} answered instead of failing:\n{result.stdout}\n'
            f'fix: exit nonzero when the base cannot be read\n{WHY}')
print(f'PASS: ci-changes.py plans {len(CASES)} changes correctly and refuses a base it cannot read')
