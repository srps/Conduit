#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for ci-verdict.py, and the check that swift.yml's verdict job waits for every other job."""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

script = Path(__file__).with_name('ci-verdict.py')
workflow = script.resolve().parent.parent / '.github' / 'workflows' / 'swift.yml'


def verdict(needs):
    return subprocess.run([sys.executable, str(script)], capture_output=True, text=True,
                          env={**os.environ, 'NEEDS': json.dumps(needs)})


def run(plan='success', outputs=None, **results):
    jobs = {name.replace('_', '-'): {'result': result, 'outputs': {}} for name, result in results.items()}
    return verdict({'vpn-model-plan': {'result': plan, 'outputs': outputs or {}}, **jobs})


accepted = [
    ('every job passed', run(tests='success', outputs={'reference-matrix': '{}'}, vpn_model_reference='success')),
    ('no reference planned', run(tests='success', vpn_model_reference='skipped', vpn_model_platform='skipped')),
    ('detection not planned', run(outputs={'detection': 'false'}, vpn_model_shard='skipped')),
]
rejected = [
    ('a failed job', run(tests='failure'), 'tests: failure'),
    ('a cancelled job', run(tests='cancelled'), 'tests: cancelled'),
    ('a skipped job no plan explains', run(tests='skipped'), 'tests: skipped'),
    ('a planned reference that was skipped', run(outputs={'reference-matrix': '{}'}, vpn_model_reference='skipped'),
     'vpn-model-reference: skipped'),
    ('a planned shard that was skipped', run(outputs={'detection': 'true'}, vpn_model_shard='skipped'),
     'vpn-model-shard: skipped'),
    ('skips under a failed plan', run(plan='failure', vpn_model_reference='skipped'), 'vpn-model-reference: skipped'),
    ('no results at all', verdict({}), 'no job results'),
]
for label, result in accepted:
    assert result.returncode == 0, (label, 'was rejected', result.stderr)
for label, result, expected in rejected:
    assert result.returncode != 0, (label, 'was accepted', result.stdout)
    for text in (expected, 'fix: ', 'why: ', 'see: '):
        assert text in result.stderr, (label, 'failure does not say', text, result.stderr)

jobs = re.split(r'^  ([\w-]+):$', workflow.read_text().split('\njobs:\n', 1)[1], flags=re.MULTILINE)
bodies = dict(zip(jobs[1::2], jobs[2::2]))
needs = re.search(r'^    needs: \[(.*?)\]$', bodies['verdict'], re.MULTILINE | re.DOTALL)
waited = {name.strip() for name in needs.group(1).split(',')}
assert waited == set(bodies) - {'verdict'}, (
    'swift.yml: `needs` of the verdict job must name every other job, because main requires only the verdict '
    f'(decision 0062). Missing: {sorted(set(bodies) - {"verdict"} - waited)}; unknown: {sorted(waited - set(bodies))}')
print(f'PASS: CI verdict accepts {len(accepted)} outcomes, rejects {len(rejected)}, and waits for all {len(waited)} jobs')
