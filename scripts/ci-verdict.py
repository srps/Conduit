#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The one verdict swift.yml reports, as the check `CI verdict` that main requires (decision 0062).

Reads the workflow's `needs` context as JSON from $NEEDS. Every job must have succeeded. A skipped job passes only
when SKIPPABLE names it and its plan job's output says there was nothing for it to do; GitHub reports a skipped job
as passing, so an unexplained skip has to fail here. test-ci-verdict.py checks that no job of the workflow is left
out of `needs`.
"""
import json
import os
import sys

# Job -> the job that plans it, and the output and value that plan no work for it.
SKIPPABLE = {
    'build': ('changes', 'build', 'none'),
    'packaging': ('changes', 'packaging', 'none'),
    'build-tests': ('changes', 'tests', 'none'),
    'tests': ('changes', 'tests', 'none'),
    'simulator': ('changes', 'simulator', 'none'),
    'vpn-model-shard': ('vpn-model-plan', 'detection', 'false'),
    'vpn-model-reference': ('vpn-model-plan', 'reference-matrix', 'none'),
    'vpn-model-compare': ('vpn-model-plan', 'reference-matrix', 'none'),
    'vpn-model-platform': ('vpn-model-plan', 'reference-matrix', 'none'),
}
WHY = (
    'why: main requires only this check, and GitHub counts a skipped job as passing. A job that failed, was cancelled '
    'or never ran must not merge as if it had passed.\n'
    'see: docs/decisions/0062-one-required-check-on-main.md. A job that may be skipped on purpose goes in SKIPPABLE '
    'with the plan job and output that say so.'
)


def planned_skip(name, needs):
    if name not in SKIPPABLE:
        return False
    planner, output, value = SKIPPABLE[name]
    plan = needs.get(planner, {})
    if plan.get('result') != 'success':
        return False
    return plan.get('outputs', {}).get(output) == value


def problems(needs):
    found = [] if needs else ['no job results were passed in; fix: set NEEDS to ${{ toJSON(needs) }}']
    for name, job in needs.items():
        result = job.get('result')
        if result == 'success' or (result == 'skipped' and planned_skip(name, needs)):
            continue
        fix = 'find why it was skipped in the run summary' if result == 'skipped' else 'open the job in this run and fix or rerun it'
        found.append(f'{name}: {result}; fix: {fix}')
    return found


if __name__ == '__main__':
    needs = json.loads(os.environ.get('NEEDS') or '{}')
    found = problems(needs)
    for problem in found:
        print(f'FAIL {problem}', file=sys.stderr)
    if found:
        sys.exit(WHY)
    for name, job in needs.items():
        print(f'{job["result"]:8} {name}')
