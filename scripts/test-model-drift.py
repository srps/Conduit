#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for check-model-drift.py: which changes to covered code need the model or its record to change too."""
import importlib.util
from pathlib import Path

path = Path(__file__).resolve().with_name('check-model-drift.py')
spec = importlib.util.spec_from_file_location('drift', path)
drift = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drift)
WHY = 'why: a missed change lets a model go stale while it still passes; a false alarm teaches people to wave it through\n' \
      'see: docs/decisions/0067-ci-runs-what-a-change-needs.md'

MODULE, SKILL = drift.SPECS['detection']
SHARED = 'Shared.swift'
COVERAGE = {'detection': {SHARED: ['handle', 'monitor.setOnChange'], 'Whole.swift': '*'}}
CODE = '''final class Host {
    init() {
        monitor.setOnChange { [weak self] report in
            self?.take(report)
        }
        startTimer()
    }

    /// Takes a report.
    func handle(
        _ report: Report,
        then done: () -> Void = {}
    ) async -> Bool {
        log("brace } and \\(names.map { "\\($0) }" })") // }
        guard admits(report) else { return false }
        return true
    }

    func other() { work() }
}
'''
FILES = {SHARED: CODE, 'Whole.swift': 'let bound = 3 // three\nlet name = "a b"\n', MODULE: 'Init == TRUE\n',
         SKILL: '## Run it\n\nrun\n\n## Coverage record\n\nSynced.\n\n## Bounds\n\nnone\n'}


def edit(*changes):
    files = dict(FILES)
    for name, old, new in changes:
        assert old in files[name], old
        files[name] = files[name].replace(old, new)
    return files


BODY = (SHARED, 'return true', 'return !stopped')
passing = {
    'nothing': edit(),
    'another function of a shared file': edit((SHARED, 'work()', 'work(twice: true)')),
    'the code beside a covered statement': edit((SHARED, 'startTimer()', 'startTimers()')),
    'comments and spacing': edit((SHARED, '// }', '// a note {'), (SHARED, 'return true', 'return  true'), ('Whole.swift', 'three', '3')),
    'a covered function and the model': edit(BODY, (MODULE, 'TRUE', 'FALSE')),
    'a covered function and its record': edit(BODY, (SKILL, 'Synced.', 'Synced; the stop check is not modelled.')),
}
failing = {
    'a covered function': (edit(BODY), f'{SHARED}: handle'),
    'the signature of a covered function': (edit((SHARED, 'async -> Bool', 'async throws -> Bool')), f'{SHARED}: handle'),
    'a string in a covered function': (edit((SHARED, 'brace }', 'brace {')), f'{SHARED}: handle'),
    'spacing in a string of a covered function': (edit((SHARED, 'brace }', 'brace  }')), f'{SHARED}: handle'),
    'spacing in a string of a file covered whole': (edit(('Whole.swift', '"a b"', '"ab"')), 'Whole.swift'),
    'a covered statement': (edit((SHARED, 'self?.take(report)', 'self?.drop(report)')), f'{SHARED}: monitor.setOnChange'),
    'a file covered whole': (edit(('Whole.swift', '3 ', '4 ')), 'Whole.swift'),
    'a covered function and another section of the guide': (edit(BODY, (SKILL, 'none', 'some')), f'{SHARED}: handle'),
    'a covered function renamed away': (edit((SHARED, 'func handle(', 'func accept(')), 'names `handle`'),
    'a covered file gone': ({name: text for name, text in FILES.items() if name != 'Whole.swift'}, 'does not exist'),
    'the record gone': (edit((SKILL, '## Coverage record', '## Notes')), 'no "## Coverage record"'),
}
for label, files in passing.items():
    found = drift.problems(COVERAGE, FILES.get, files.get)
    assert not found, f'FAIL {label} was stopped:\n{found}\nfix: correct `covered` or `problems` in check-model-drift.py\n{WHY}'
for label, (files, expected) in failing.items():
    found = '\n'.join(drift.problems(COVERAGE, FILES.get, files.get))
    assert expected in found and 'fix: ' in found, (
        f'FAIL {label} was not reported with {expected!r} and a fix:\n{found or "nothing"}\n'
        f'fix: correct `covered` or `problems` in check-model-drift.py\n{WHY}')
parts = drift.covered(CODE, ['handle', 'monitor.setOnChange', 'gone'])
assert parts['handle'].endswith('returntrue}') and parts['monitor.setOnChange'].endswith('}') and parts['gone'] is None, (
    f'FAIL a declaration was cut at the wrong brace: {parts}\nfix: correct `scan` or `extent`\n{WHY}')
print(f'PASS: check-model-drift.py lets {len(passing)} changes through and stops {len(failing)}')
