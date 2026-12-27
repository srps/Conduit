#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for saved-build.py: which files look unchanged to SwiftPM after a build is restored."""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).resolve().with_name('saved-build.py')
WHY = ('why: a changed file that keeps its old time is not compiled, and a pull request passes on code it did not build\n'
       'see: docs/decisions/0068-pull-requests-start-from-mains-build.md')
OLD, NEW = 1_600_000_000_123_456_789, 1_700_000_000_000_000_000


def run(root, mode):
    result = subprocess.run([sys.executable, SCRIPT, mode], cwd=root, capture_output=True, text=True)
    assert result.returncode == 0, f'FAIL saved-build.py {mode}: {result.stderr}\nfix: correct `{mode}`\n{WHY}'
    return result.stdout


with tempfile.TemporaryDirectory() as scratch:
    root = Path(scratch)
    files = {name: root / name for name in ('same.swift', 'edited.swift', 'uncommitted.swift', 'sp ace.swift', 'new.swift')}
    subprocess.run(['git', 'init', '-q'], cwd=root, check=True)

    def write(text, *names, time):
        for name in names:
            files[name].write_text(text)
            os.utime(files[name], ns=(time, time))
        subprocess.run(['git', 'add', '.'], cwd=root, check=True)

    write('let a = 1\n', 'same.swift', 'edited.swift', 'uncommitted.swift', 'sp ace.swift', time=OLD)
    assert 'from scratch' in run(root, 'restore'), f'FAIL no saved build was not reported\nfix: correct `restore`\n{WHY}'
    (root / '.build').mkdir()
    (root / '.gitignore').write_text('.build\n')
    run(root, 'save')
    write('let a = 1\n', 'same.swift', 'uncommitted.swift', 'sp ace.swift', time=NEW)
    write('let a = 2\n', 'edited.swift', 'new.swift', time=NEW)
    files['uncommitted.swift'].write_text('let a = 3\n')
    os.utime(files['uncommitted.swift'], ns=(NEW, NEW))
    run(root, 'restore')
    for name, expected in {'same.swift': OLD, 'sp ace.swift': OLD, 'edited.swift': NEW, 'uncommitted.swift': NEW, 'new.swift': NEW}.items():
        found = files[name].stat().st_mtime_ns
        assert found == expected, f'FAIL {name} has time {found}, expected {expected}\nfix: correct `restore`\n{WHY}'
print('PASS: saved-build.py gives unchanged files their time back and leaves changed ones new')
