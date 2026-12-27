#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pack a compiled ConduitTests.xctest bundle once and run one shard via xctest (decision 0069).

    python3 scripts/xctest-shard.py pack ARCHIVE.tar
    python3 scripts/xctest-shard.py run ARCHIVE.tar [--filter REGEX ...] [--skip REGEX ...]

`pack` queries SwiftPM for the compiled test binary and full test list (`swift test --skip-build --list-tests`),
verifies every compiled class maps to exactly one shard in `scripts/check.py`, and archives `ConduitTests.xctest`
and `test-list.txt` in a tar file so Unix permissions, symlinks, and the ad-hoc signature survive GitHub artifact
upload/download intact.

`run` extracts the tar archive to a temporary directory, filters `test-list.txt` with the same `--filter` / `--skip`
regexes `scripts/check.py` uses for `swift test`, and executes `xcrun xctest -XCTest <classes> ConduitTests.xctest`
with zero SwiftPM resolution or compilation.
"""
import argparse
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TEST_SPECIFIER = re.compile(r'^[A-Za-z_]\w*\.[A-Za-z_]\w*/[A-Za-z_]\w*$')
EXECUTED_RE = re.compile(r'Executed (\d+) tests?,')
BUNDLE_NAME = 'ConduitTests.xctest'
TEST_LIST_NAME = 'test-list.txt'
MIN_CLASSES = 100
WHY = (
    'why: the three CI test shards execute the bundle built once in build-tests; a broken archive, empty filter, or '
    'unmatched shard would skip tests while reporting PASS\n'
    'see: docs/decisions/0069-build-tests-once-per-run.md'
)


def fail(message, fix):
    sys.exit(f'FAIL {message}\nfix: {fix}\n{WHY}')


def load_check_module():
    spec = importlib.util.spec_from_file_location('check', Path(__file__).resolve().with_name('check.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def parse_test_list(text):
    """Extract `Module.Class/testMethod` lines from `swift test --list-tests` output."""
    return [line.strip() for line in text.splitlines() if TEST_SPECIFIER.match(line.strip())]


def select_classes(specifiers, filters=(), skips=()):
    """Sorted unique `Module.Class` names whose test specifiers match `filters` and avoid `skips`."""
    classes = set()
    for specifier in specifiers:
        if filters and not any(re.search(pattern, specifier) for pattern in filters):
            continue
        if any(re.search(pattern, specifier) for pattern in skips):
            continue
        classes.add(specifier.split('/', 1)[0])
    return sorted(classes)


def verify_partition(specifiers, parts):
    """Verify every compiled test specifier belongs to exactly one shard in `check.PARTS`."""
    shards = [
        set(select_classes(specifiers, filters=(parts[0],))),
        set(select_classes(specifiers, filters=(parts[1],))),
        set(select_classes(specifiers, skips=(parts[0], parts[1]))),
    ]
    all_classes = {specifier.split('/', 1)[0] for specifier in specifiers}
    for name in sorted(all_classes):
        owners = [index + 1 for index, shard in enumerate(shards) if name in shard]
        if len(owners) != 1:
            fail(f'{name} belongs to shards {owners} instead of exactly one shard',
                 'update PARTS in scripts/check.py so every compiled test class runs in exactly one shard')
    for index, shard in enumerate(shards, start=1):
        if not shard:
            fail(f'shard tests-{index} matched 0 test classes',
                 'update PARTS in scripts/check.py so every shard runs tests')
    return all_classes, shards


def pack(archive_path, min_classes=MIN_CLASSES):
    bin_result = subprocess.run(['xcrun', 'swift', 'build', '--show-bin-path'], cwd=ROOT, capture_output=True, text=True)
    if bin_result.returncode != 0:
        fail(f'could not resolve SwiftPM bin path: {bin_result.stderr.strip()}',
             'run `xcrun swift build --build-tests` before packing the test bundle')
    bin_dir = Path(bin_result.stdout.strip())
    bundle = bin_dir / BUNDLE_NAME
    if not bundle.is_dir():
        fail(f'{bundle} does not exist',
             'run `xcrun swift build --build-tests` before packing the test bundle')

    listed = subprocess.run(['xcrun', 'swift', 'test', '--skip-build', '--list-tests'],
                            cwd=ROOT, capture_output=True, text=True)
    if listed.returncode != 0:
        fail(f'`swift test --skip-build --list-tests` failed (exit {listed.returncode}): {listed.stderr.strip()}',
             'ensure the test target compiled cleanly before packing')

    specifiers = parse_test_list(listed.stdout)
    check = load_check_module()
    classes, shards = verify_partition(specifiers, check.PARTS)
    if len(classes) < min_classes:
        fail(f'found only {len(classes)} test classes (expected at least {min_classes})',
             'check whether `swift test --list-tests` changed its output format')

    archive = Path(archive_path)
    archive.parent.mkdir(parents=True, exist_ok=True)
    resource_bundles = sorted(path.name for path in bin_dir.glob('*.bundle') if path.is_dir())
    with tempfile.TemporaryDirectory(prefix='xctest-pack-') as staging:
        list_file = Path(staging) / TEST_LIST_NAME
        list_file.write_text('\n'.join(specifiers) + '\n')
        tar = subprocess.run(
            ['tar', '-cf', str(archive), '-C', str(bin_dir), BUNDLE_NAME, *resource_bundles, '-C', staging, TEST_LIST_NAME],
            capture_output=True, text=True
        )
        if tar.returncode != 0:
            fail(f'tar failed (exit {tar.returncode}): {tar.stderr.strip()}',
                 'check disk space and archive path permissions')

    size_mb = archive.stat().st_size / (1024 * 1024)
    counts = ', '.join(f'tests-{index}={len(shard)}' for index, shard in enumerate(shards, start=1))
    print(f'Packed {archive} ({size_mb:.1f} MiB): {len(classes)} classes ({counts}), {len(specifiers)} tests, '
          f'{len(resource_bundles)} resource bundles', flush=True)


def run_shard(archive_path, filters, skips):
    archive = Path(archive_path)
    if not archive.is_file():
        fail(f'test bundle archive {archive} does not exist',
             'download the `test-bundle` artifact from `build-tests` before running shards')

    with tempfile.TemporaryDirectory(prefix='xctest-shard-') as staging:
        staging_dir = Path(staging)
        tar = subprocess.run(['tar', '-xf', str(archive), '-C', str(staging_dir)], capture_output=True, text=True)
        if tar.returncode != 0:
            fail(f'could not extract {archive} (exit {tar.returncode}): {tar.stderr.strip()}',
                 'verify the uploaded test-bundle archive is intact')

        bundle = staging_dir / BUNDLE_NAME
        list_file = staging_dir / TEST_LIST_NAME
        if not bundle.is_dir() or not list_file.is_file():
            fail(f'extracted archive is missing {BUNDLE_NAME} or {TEST_LIST_NAME}',
                 'pack the test bundle with `scripts/xctest-shard.py pack`')

        specifiers = parse_test_list(list_file.read_text())
        classes = select_classes(specifiers, filters=filters, skips=skips)
        if not classes:
            fail(f'filter={filters} skip={skips} matched 0 test classes out of {len(specifiers)} specifiers',
                 'check PARTS in scripts/check.py against test-list.txt')

        print(f'Running {len(classes)} test classes from {archive.name} via xctest', flush=True)
        command = ['xcrun', 'xctest', '-XCTest', ','.join(classes), str(bundle)]
        env = {**os.environ, 'PACKAGE_RESOURCE_BUNDLE_PATH': str(staging_dir)}
        process = subprocess.Popen(
            command, cwd=ROOT, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT
        )
        executed_total = 0
        assert process.stdout is not None
        with process.stdout:
            for raw in process.stdout:
                sys.stdout.buffer.write(raw)
                sys.stdout.buffer.flush()
                match = EXECUTED_RE.search(raw.decode('utf-8', errors='replace'))
                if match:
                    executed_total += int(match.group(1))
        status = process.wait()
        if status != 0:
            sys.exit(status)
        if executed_total == 0:
            fail(f'xctest exited 0 after running 0 tests for {len(classes)} selected classes',
                 'verify `-XCTest` specifier format matches the compiled bundle')


def main():
    parser = argparse.ArgumentParser(description='Pack and run sharded ConduitTests.xctest bundles.')
    sub = parser.add_subparsers(dest='mode', required=True)

    pack_parser = sub.add_parser('pack', help='Archive ConduitTests.xctest and its compiled test list.')
    pack_parser.add_argument('archive', help='Output .tar path.')
    pack_parser.add_argument('--min-classes', type=int, default=MIN_CLASSES, help=argparse.SUPPRESS)

    run_parser = sub.add_parser('run', help='Extract a packed test bundle and run matching classes via xctest.')
    run_parser.add_argument('archive', help='Input .tar path.')
    run_parser.add_argument('--filter', action='append', default=[], dest='filters')
    run_parser.add_argument('--skip', action='append', default=[], dest='skips')

    args = parser.parse_args()
    if args.mode == 'pack':
        pack(args.archive, min_classes=args.min_classes)
    else:
        run_shard(args.archive, args.filters, args.skips)


if __name__ == '__main__':
    main()
