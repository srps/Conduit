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


def mac(changes='success', outputs=None, **results):
    jobs = {name: {'result': result, 'outputs': {}} for name, result in results.items()}
    return verdict({'changes': {'result': changes, 'outputs': outputs or {}}, **jobs})


def run(plan='success', outputs=None, **results):
    jobs = {name.replace('_', '-'): {'result': result, 'outputs': {}} for name, result in results.items()}
    return verdict({'vpn-model-plan': {'result': plan, 'outputs': outputs or {}}, **jobs})


accepted = [
    ('every job passed', run(tests='success', outputs={'reference-matrix': '{}'}, vpn_model_reference='success')),
    ('tlx alone', run(outputs={'reference-matrix': 'none', 'detection': 'true', 'override': 'true'},
                      vpn_model_shard='success', vpn_model_detection='success', vpn_model_override='success',
                      vpn_model_reference='skipped', vpn_model_compare='skipped', vpn_model_platform='skipped')),
    ('neither model changed', run(outputs={'reference-matrix': 'none', 'detection': 'false', 'override': 'false'},
                                  vpn_model_shard='skipped', vpn_model_reference='skipped', vpn_model_compare='skipped', vpn_model_platform='skipped')),
    ('detection not planned', run(outputs={'detection': 'false'}, vpn_model_shard='skipped')),
    ('Mac jobs a documentation change skips',
     mac(outputs={'build': 'none', 'tests': 'none', 'simulator': 'none'}, build='skipped', **{'build-tests': 'skipped'}, tests='skipped', simulator='skipped')),
    ('one Mac job the change does not need',
     mac(outputs={'build': 'build', 'tests': 'none', 'simulator': 'none'}, build='success', **{'build-tests': 'skipped'}, tests='skipped', simulator='skipped')),
]
rejected = [
    ('a failed job', run(tests='failure'), 'tests: failure'),
    ('a cancelled job', run(tests='cancelled'), 'tests: cancelled'),
    ('a skipped job no plan explains', run(tests='skipped'), 'tests: skipped'),
    ('a planned reference that was skipped', run(outputs={'reference-matrix': '{}'}, vpn_model_reference='skipped'),
     'vpn-model-reference: skipped'),
    ('a planned comparison that was skipped', run(outputs={'reference-matrix': '{}'}, vpn_model_compare='skipped'),
     'vpn-model-compare: skipped'),
    ('a planned platform that was skipped', run(outputs={'reference-matrix': '{}'}, vpn_model_platform='skipped'),
     'vpn-model-platform: skipped'),
    ('a missing reference plan', run(vpn_model_reference='skipped'), 'vpn-model-reference: skipped'),
    ('an empty reference plan', run(outputs={'reference-matrix': ''}, vpn_model_platform='skipped'),
     'vpn-model-platform: skipped'),
    ('a planned shard that was skipped', run(outputs={'detection': 'true'}, vpn_model_shard='skipped'),
     'vpn-model-shard: skipped'),
    ('skips under a failed plan', run(plan='failure', outputs={'reference-matrix': 'none'}, vpn_model_reference='skipped'),
     'vpn-model-reference: skipped'),
    ('a Mac job skipped though code changed', mac(outputs={'build': 'build'}, build='skipped'), 'build: skipped'),
    ('a Mac job skipped with no answer from changes', mac(simulator='skipped'), 'simulator: skipped'),
    ('Mac jobs skipped because changes failed', mac(changes='failure', outputs={'tests': 'none'}, tests='skipped'),
     'tests: skipped'),
    ('a failed Mac job on a documentation change', mac(outputs={'tests': 'none'}, tests='failure'), 'tests: failure'),
    ('no results at all', verdict({}), 'no job results'),
]
WHY = (
    'why: main requires only CI verdict, so a wrong verdict merges unverified work or blocks every merge\n'
    'see: docs/decisions/0062-one-required-check-on-main.md; if the rule itself changed, change that record and this '
    'fixture together'
)
for label, result in accepted:
    assert result.returncode == 0, (
        f'ci-verdict.py rejected {label}:\n{result.stderr}\n'
        f'fix: let `problems` accept it, or correct its plan output in SKIPPABLE\n{WHY}')
for label, result, expected in rejected:
    assert result.returncode != 0, (
        f'ci-verdict.py accepted {label}:\n{result.stdout}\n'
        f'fix: make `problems` report every result but success, and `planned_skip` excuse only what the plan says\n{WHY}')
    for text in (expected, 'fix: ', 'why: ', 'see: '):
        assert text in result.stderr, (
            f'ci-verdict.py rejected {label} without saying "{text}":\n{result.stderr}\n'
            f'fix: restore it in `problems` or WHY, so whoever hits the failure can act on it\n{WHY}')

jobs = re.split(r'^  ([\w-]+):$', workflow.read_text().split('\njobs:\n', 1)[1], flags=re.MULTILINE)
bodies = dict(zip(jobs[1::2], jobs[2::2]))
for job in ('vpn-model-reference', 'vpn-model-compare', 'vpn-model-platform'):
    assert "    if: needs.vpn-model-plan.outputs.reference-matrix != 'none'" in bodies[job], (
        f"swift.yml: {job} must run unless the plan explicitly skips the reference\n"
        f"fix: use the same reference-matrix guard for both jobs so a checker upgrade compares all platforms (0070)\n{WHY}")
needs = re.search(r'^    needs: \[(.*?)\]$', bodies['verdict'], re.MULTILINE | re.DOTALL)
waited = {name.strip() for name in needs.group(1).split(',')}
assert waited == set(bodies) - {'verdict'}, (
    f'swift.yml: `needs` of the verdict job is missing {sorted(set(bodies) - {"verdict"} - waited)} and names unknown '
    f'jobs {sorted(waited - set(bodies))}\nfix: list every other job of the workflow in `needs`\n{WHY}')
release = workflow.with_name('release.yml').read_text()
draft = release.split('\n  draft-release:\n')[-1]
assert re.search(r'^    needs: \[[^\]]*\bvpn-model-compare\b[^\]]*\]$', draft, re.MULTILINE), (
    'release.yml would draft before comparing the independent runners. Add vpn-model-compare to the draft-release '
    'dependencies so missing or disagreeing searches block a release (decision 0071).')
print(f'PASS: CI verdict accepts {len(accepted)} outcomes, rejects {len(rejected)}, and waits for all {len(waited)} jobs')
