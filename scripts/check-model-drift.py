#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fail when a change to code a TLA+ model covers leaves the model and its coverage record as they were (decision 0067).

    python3 scripts/check-model-drift.py          # the working tree against the merge base with origin/main
    python3 scripts/check-model-drift.py BASE HEAD  # one commit against another

`formal/vpn-detection/coverage.json` names the covered code: whole files ("*"), or in a file shared with other work the
declarations the model describes. An entry with a dot is a statement to find by its text, such as a callback's
registration. Comments, and spacing outside strings, do not count as changes.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
COVERAGE = 'formal/vpn-detection/coverage.json'
SPECS = {'detection': ('formal/vpn-detection/VPNDetection.tla', '.claude/skills/vpn-detection-model/SKILL.md'),
         'override': ('formal/vpn-detection/VPNDNSOverride.tla', '.claude/skills/vpn-dns-override-model/SKILL.md')}
WHY = ('why: a model that no longer describes the code still passes, and then proves nothing about it\n'
       'see: docs/decisions/0067-ci-runs-what-a-change-needs.md')
TOKEN = re.compile(r'//[^\n]*|/\*|(#*)("""|")')


def git(*arguments, missing_ok=False):
    result = subprocess.run(['git', *arguments], cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        if missing_ok:
            return None
        sys.exit(f'FAIL git {" ".join(arguments)}: {result.stderr.strip()}\n'
                 f'fix: check out the full history (fetch-depth: 0), or `git fetch origin main`\n{WHY}')
    return result.stdout


def string_end(text, at, hashes, quote):
    """The index after a string literal whose contents start at `at`, interpolations included."""
    escape, close = '\\' + hashes, quote + hashes
    while at < len(text):
        if text.startswith(close, at):
            return at + len(close)
        if text.startswith(escape + '(', at):
            at, depth = at + len(escape) + 1, 1
            while at < len(text) and depth:
                inner = TOKEN.match(text, at)
                if inner and inner[2]:
                    at = string_end(text, inner.end(), inner[1], inner[2])
                    continue
                depth += {'(': 1, ')': -1}.get(text[at], 0)
                at += 1
        elif text.startswith(escape, at):
            at += len(escape) + 1
        else:
            at += 1
    return at


def scan(text):
    """The source without comments, and the same with every string blanked, so that its braces are all code."""
    code, shape, at = [], [], 0
    while at < len(text):
        found = TOKEN.search(text, at)
        until = found.start() if found else len(text)
        code.append(text[at:until])
        shape.append(text[at:until])
        if not found:
            break
        at = found.end()
        if found[2]:
            end = string_end(text, at, found[1], found[2])
            code.append(text[until:end])
            shape.append('_' * (end - until))
            at = end
        elif found[0] == '/*':
            depth = 1
            while depth and at < len(text):
                mark = text[at:at + 2]
                depth += {'/*': 1, '*/': -1}.get(mark, 0)
                at += 2 if mark in ('/*', '*/') else 1
    return ''.join(code), ''.join(shape)


def extent(shape, start):
    """The index after the declaration or statement at `start`: its closing brace, or the end of a line that opens none."""
    depth = 0
    for at in range(start, len(shape)):
        if shape[at] in '([{':
            depth += 1
        elif shape[at] in ')]}':
            depth -= 1
            if depth < 0:
                return at
            # A closure argument's brace is inside the call's parenthesis, so depth 0 here is the body's end.
            if depth == 0 and shape[at] == '}':
                return at + 1
        elif shape[at] == '\n' and depth == 0 and not re.match(r'\s*(\{|->|async\b|throws\b|where\b)', shape[at:at + 200]):
            return at
    return len(shape)


def covered(text, names):
    """name -> the text of every declaration or statement of that name, without the spacing outside its strings."""
    code, shape = scan(text)

    def packed(start, end):
        return ''.join(code[at] for at in range(start, end) if not shape[at].isspace())

    if names == '*':
        return {'*': packed(0, len(code))}
    parts = {}
    for name in names:
        pattern = re.escape(name) if '.' in name else rf'\b(?:func|var|let|init)\s+{re.escape(name)}\b'
        found = [packed(m.start(), extent(shape, m.start())) for m in re.finditer(pattern, shape)]
        parts[name] = '\n'.join(found) if found else None
    return parts


def record(text):
    """A skill's coverage record: the section a reviewer confirms the model against."""
    found = re.search(r'^## Coverage record$(.*?)(?=^## |\Z)', text or '', re.MULTILINE | re.DOTALL)
    return found[1] if found else None


def problems(coverage, before, after):
    """`before` and `after` give a file's text, or None. Returns what to say about each spec that drifted."""
    found = []
    for spec, files in coverage.items():
        module, skill = SPECS[spec]
        if record(after(skill)) is None:
            found.append(f'{skill} has no "## Coverage record" section\nfix: restore it; it says what the {spec} model covers')
        drifted = []
        for path, names in files.items():
            new = after(path)
            if new is None:
                found.append(f'{COVERAGE} names {path}, which does not exist\n'
                             f'fix: follow the code to its new file there and in the coverage record of {skill}')
                continue
            now = covered(new, names)
            for name in (name for name, text in now.items() if text is None):
                found.append(f'{COVERAGE} names `{name}` in {path}, which has none\n'
                             f'fix: name what replaced it there and in the coverage record of {skill}')
            old = before(path)
            was = covered(old, names) if old is not None else {}
            # Code newly listed was not covered before, so there is nothing for it to have drifted from.
            drifted += [path if name == '*' else f'{path}: {name}' for name in now if was.get(name) not in (None, now[name])]
        if drifted and before(module) == after(module) and record(before(skill)) == record(after(skill)):
            found.append(f'the {spec} model covers code this changes, and neither the model nor its coverage record changed:\n  '
                         + '\n  '.join(drifted)
                         + f'\nfix: if a modelled step changed, change {module} and run\n'
                         f'  python3 formal/vpn-detection/check.py --engine tlx --mutants --spec {spec}\n'
                         f'  If none did, say in the coverage record of {skill} what changed and why the model still holds')
    return found


def main(arguments):
    if len(arguments) not in (0, 2):
        sys.exit('usage: check-model-drift.py [BASE HEAD]')
    if arguments:
        base, head = arguments
        after = lambda path: git('show', f'{head}:{path}', missing_ok=True)
    else:
        base = git('merge-base', 'origin/main', 'HEAD').strip()
        after = lambda path: (ROOT / path).read_text() if (ROOT / path).is_file() else None
    git('rev-parse', '--verify', f'{base}^{{commit}}')
    found = problems(json.loads((ROOT / COVERAGE).read_text()), lambda path: git('show', f'{base}:{path}', missing_ok=True), after)
    if found:
        sys.exit('\n\n'.join(f'FAIL {problem}' for problem in found) + f'\n{WHY}')
    print('PASS the VPN models or their coverage records follow every change to the code they cover')


if __name__ == '__main__':
    main(sys.argv[1:])
