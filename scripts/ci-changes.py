#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Plan swift.yml's Mac jobs from the files a pull request changes (decisions 0063 and 0067).

    python3 scripts/ci-changes.py BASE     # what the changes since BASE need
    python3 scripts/ci-changes.py          # no base to compare with, so everything runs

Prints one output per job on stdout, `build=`, `packaging=`, `tests=` and `simulator=`, naming the checks of scripts/check.py to run or
`none`, and the reason on stderr. A file no check names, a pull request with no changed file, and a change to CI itself
run everything. Documentation runs no Mac job.
"""
import contextlib
import importlib.util
import subprocess
import sys
from pathlib import Path


def is_documentation(path):
    """docs/, and Markdown outside the package. Under Sources/ and Tests/ a file can become a bundled resource."""
    if path.startswith(('Sources/', 'Tests/')):
        return False
    return path.startswith('docs/') or path.endswith('.md')


def changed_files(base):
    # --no-renames lists both ends of a move, so code moved into docs/ still counts as code.
    result = subprocess.run(['git', 'diff', '--name-only', '--no-renames', '-z', f'{base}...HEAD'],
                            capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f'FAIL cannot list the files changed since {base}: {result.stderr.strip()}\n'
                 'fix: check out the full history (fetch-depth: 0) and pass a base that exists\n'
                 'why: without the list this cannot tell what a change needs, and a wrong guess would skip a check\n'
                 'see: docs/decisions/0067-ci-runs-what-a-change-needs.md')
    return [path for path in result.stdout.split('\0') if path]


def planned(files):
    path = Path(__file__).resolve().with_name('check.py')
    spec = importlib.util.spec_from_file_location('check', path)
    check = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(check)
    jobs = {}
    with contextlib.redirect_stdout(sys.stderr):
        for job, names in check.plan(files, is_documentation).items():
            if job != 'checks':  # It always runs.
                key = 'tests' if job == 'build-tests' or job.startswith('tests-') else job
                jobs.setdefault(key, []).extend(names)
    return jobs


if __name__ == '__main__':
    if len(sys.argv) > 2 or sys.argv[1:] == ['']:
        sys.exit('usage: ci-changes.py [BASE]')
    files = changed_files(sys.argv[1]) if len(sys.argv) == 2 else None
    print('no base to compare with' if files is None else f'{len(files)} changed files', file=sys.stderr)
    for job, names in planned(files).items():
        print(f'{job}: {len(names)} checks', file=sys.stderr)
        print(f'{job}={",".join(names) or "none"}')
