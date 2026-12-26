#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Say whether a pull request needs swift.yml's Mac jobs (decision 0063).

    python3 scripts/ci-changes.py BASE     # `mac=false` when every file changed since BASE is documentation
    python3 scripts/ci-changes.py          # `mac=true`: no base to compare with, so everything runs

Prints the job output on stdout and the reason on stderr. Anything it does not know to be documentation needs the Mac
jobs, and so does a pull request with no changed file.
"""
import subprocess
import sys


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
                 'why: without the list this cannot tell a documentation change from code, and a wrong guess would skip '
                 'the Mac jobs\nsee: docs/decisions/0063-documentation-skips-the-mac-jobs.md')
    return [path for path in result.stdout.split('\0') if path]


if __name__ == '__main__':
    if len(sys.argv) > 2 or sys.argv[1:] == ['']:
        sys.exit('usage: ci-changes.py [BASE]')
    if len(sys.argv) == 1:
        mac, reason = True, 'no base to compare with'
    else:
        files = changed_files(sys.argv[1])
        code = [path for path in files if not is_documentation(path)]
        mac = bool(code) or not files
        reason = f'{code[0]} is not documentation' if code else f'{len(files)} changed files, all documentation'
    print(f'Mac jobs {"run" if mac else "skip"}: {reason}', file=sys.stderr)
    print(f'mac={"true" if mac else "false"}')
