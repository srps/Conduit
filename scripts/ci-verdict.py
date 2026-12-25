#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""The one verdict swift.yml reports, as the check `CI verdict` that main requires (decision 0062).

Reads the workflow's `needs` context as JSON from $NEEDS. Every job must have succeeded. A skipped job passes only
when SKIPPABLE names it and the plan job's output says there was nothing for it to do; GitHub reports a skipped job
as passing, so an unexplained skip has to fail here. test-ci-verdict.py checks that no job of the workflow is left
out of `needs`.
"""
import json
import os
import sys

PLAN = 'vpn-model-plan'
# Job -> the plan output, and its value, that plans no work for the job.
SKIPPABLE = {
    'vpn-model-shard': ('detection', 'false'),
    'vpn-model-reference': ('reference-matrix', ''),
    'vpn-model-platform': ('reference-matrix', ''),
}
WHY = (
    'why: main requires only this check, and GitHub counts a skipped job as passing. A job that failed, was cancelled '
    'or never ran must not merge as if it had passed.\n'
    'see: docs/decisions/0062-one-required-check-on-main.md. A job that may be skipped on purpose goes in SKIPPABLE '
    'with the plan output that says so.'
)


def planned_skip(name, needs):
    plan = needs.get(PLAN, {})
    if name not in SKIPPABLE or plan.get('result') != 'success':
        return False
    output, value = SKIPPABLE[name]
    # GitHub leaves an output set to the empty string out of the context.
    return plan.get('outputs', {}).get(output, '') == value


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
