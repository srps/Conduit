#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check that the shipped license notices cover every pinned dependency (#187).

Every package in Package.resolved needs its license (and NOTICE, if it has
one) vendored verbatim under Resources/ThirdPartyLicenses/<package>/ and an
entry in NOTICE; no vendored directory may outlive its pin; bundle-app.sh must
copy the files into the app. When SwiftPM checkouts exist (after a build),
every license, notice or copying file in a checkout, at any depth, must be
vendored at the same relative path and match byte for byte. That covers
component licenses a package keeps beside the code it embeds (llhttp in
SwiftNIO, ed25519 in Sparkle), and a dependency bump that changes a license
fails here instead of shipping the old text.

Usage: check-third-party-notices.py [--require-checkouts] [ROOT]
"""
import json
import sys
from pathlib import Path

NOTICE_PREFIXES = ('license', 'notice', 'copying')
SKIPPED_PARTS = {'.git', '.build'}

ISSUE = '#187 (https://github.com/srps/Conduit/issues/187)'
LICENSES = (
    "Apache-2.0 section 4 requires a copy of the license and the dependency's NOTICE attributions with redistributed "
    "binaries (SwiftNIO and the other Apple packages), and MIT requires Sparkle's copyright and permission notice in "
    "copies of it. Released builds shipped none of them until #187, and nothing kept NOTICE in step with "
    "Package.resolved, so Sparkle was missed."
)

# Why each rule exists, and where its reasoning is recorded. Every failure prints these, so whoever hits it can fix it
# cleanly, or see that the rule no longer serves its intent.
WHY = {
    'vendored-license': (
        f'{LICENSES} The texts are vendored verbatim from the pinned checkout, so a dependency bump that changes a '
        'license, or a component license nested in a package (llhttp in SwiftNIO, ed25519 in Sparkle), fails here '
        'instead of shipping the old text.',
        f'{ISSUE}; NOTICE'),
    'notice-entry': (f'{LICENSES} NOTICE is the shipped index of those texts.', f'{ISSUE}; NOTICE'),
    'stale-vendored': (
        'The bundle ships every vendored directory, so one that outlives its pin claims a dependency the app no longer '
        'contains, and its text is never compared with a checkout again.',
        ISSUE),
    'bundle-copy': (f'{LICENSES} bundle-app.sh is what puts the texts into Conduit.app.', f'{ISSUE}; bundle-app.sh'),
    'no-checkout': (
        'bundle-app.sh runs this check with --require-checkouts so that the texts it ships are compared byte for byte '
        'with the pinned sources; without a checkout that comparison would be skipped silently.',
        f'{ISSUE}; bundle-app.sh'),
}

CHANGE_THE_RULE = (
    f'These rules carry out the license obligations in {ISSUE}. If one no longer serves them, for example a '
    'dependency is linked only at build time and never redistributed, change this script and say why in the issue or '
    'a decision record. Do not hand-edit a vendored text or drop its NOTICE entry to pass.'
)


def problem(rule, what, fix):
    why, see = WHY[rule]
    return f'[{rule}] {what}\n  fix: {fix}\n  why: {why}\n  see: {see}'

RECOPY = 'copy the license, notice and copying files from .build/checkouts/<package>/ at the version Package.resolved pins, verbatim at the same relative path'


def notice_files(directory):
    """Relative paths of license-like files under `directory`, at any depth."""
    return {
        p.relative_to(directory).as_posix()
        for p in directory.rglob('*')
        if p.is_file() and p.name.lower().startswith(NOTICE_PREFIXES)
        and not SKIPPED_PARTS.intersection(p.relative_to(directory).parts)
    }


def check(root, require_checkouts=False):
    problems = []
    pins = {pin['identity'] for pin in json.loads((root / 'Package.resolved').read_text())['pins']}
    vendored_root = root / 'Resources' / 'ThirdPartyLicenses'
    vendored = {p.name for p in vendored_root.iterdir() if p.is_dir()} if vendored_root.is_dir() else set()
    notice = (root / 'NOTICE').read_text() if (root / 'NOTICE').is_file() else ''
    checkouts = root / '.build' / 'checkouts'
    checkout_dirs = {p.name.lower(): p for p in checkouts.iterdir() if p.is_dir()} if checkouts.is_dir() else {}

    for pin in sorted(pins):
        directory = vendored_root / pin
        if pin not in vendored:
            problems.append(problem('vendored-license', f'{pin}: no Resources/ThirdPartyLicenses/{pin}/', RECOPY))
            continue
        files = notice_files(directory)
        if not any('/' not in name and name.lower().startswith('license') for name in files):
            problems.append(problem('vendored-license', f'{pin}: Resources/ThirdPartyLicenses/{pin}/ has no top-level LICENSE file',
                                    RECOPY))
        if f'ThirdPartyLicenses/{pin}/' not in notice:
            problems.append(problem('notice-entry', f'{pin}: NOTICE does not list ThirdPartyLicenses/{pin}/',
                                    'add an entry to NOTICE naming the package, its license and ThirdPartyLicenses/<package>/'))
        checkout = checkout_dirs.get(pin)
        if checkout is None:
            if require_checkouts:
                problems.append(problem('no-checkout', f'{pin}: no SwiftPM checkout under .build/checkouts to compare against',
                                        'run `swift package resolve` or `swift build` first'))
            continue
        upstream = notice_files(checkout)
        for name in sorted(upstream - files):
            problems.append(problem('vendored-license', f'{pin}: checkout has {name}, not vendored', RECOPY))
        for name in sorted(upstream & files):
            if (checkout / name).read_bytes() != (directory / name).read_bytes():
                problems.append(problem('vendored-license', f'{pin}: vendored {name} differs from the checkout', RECOPY))
    for stale in sorted(vendored - pins):
        problems.append(problem('stale-vendored', f'{stale}: vendored but not pinned in Package.resolved',
                                f'delete Resources/ThirdPartyLicenses/{stale}/ and its NOTICE entry'))

    bundle = (root / 'bundle-app.sh').read_text() if (root / 'bundle-app.sh').is_file() else ''
    for needle in ('"$SCRIPT_DIR/LICENSE" "$SCRIPT_DIR/NOTICE"', '"$SCRIPT_DIR/Resources/ThirdPartyLicenses"'):
        if needle not in bundle:
            problems.append(problem('bundle-copy', f'bundle-app.sh does not copy {needle}',
                                    'copy LICENSE, NOTICE and Resources/ThirdPartyLicenses into Contents/Resources/ in bundle-app.sh'))
    return problems


if __name__ == '__main__':
    arguments = sys.argv[1:]
    require_checkouts = '--require-checkouts' in arguments
    arguments = [a for a in arguments if a != '--require-checkouts']
    root = Path(arguments[0] if arguments else Path(__file__).resolve().parent.parent)
    problems = check(root, require_checkouts=require_checkouts)
    for found in problems:
        print(f'FAIL {found}', file=sys.stderr)
    if problems:
        print(f'\n{CHANGE_THE_RULE}', file=sys.stderr)
        sys.exit(1)
    print('PASS: every pinned dependency has vendored license text, a NOTICE entry and a bundle copy')
