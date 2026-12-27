#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for xctest-shard.py: packing ConduitTests.xctest and running filtered shards without SwiftPM."""
import importlib.util
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

SCRIPT = Path(__file__).resolve().with_name('xctest-shard.py')
WHY = (
    'why: CI builds ConduitTests once and runs the three shards through xctest-shard.py; a broken filter, lost '
    'executable bit, or silent 0-test pass would let broken code merge\n'
    'see: docs/decisions/0069-build-tests-once-per-run.md'
)


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), Path(__file__).resolve().with_name(f'{name}.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shard = load('xctest-shard')
check = load('check')

# 1. Pure parsing and shard partitioning match check.PARTS.
sample_output = '\n'.join([
    'Building for debugging...',
    'Listing tests...',
    'ConduitTests.AlphaTests/testOne',
    'ConduitTests.AlphaTests/testTwo',
    'ConduitTests.DeltaTests/testThree',
    'ConduitTests.RouterTests/testFour',
    'ConduitTests.ZebraTests/testFive',
    '',
])
specifiers = shard.parse_test_list(sample_output)
assert specifiers == [
    'ConduitTests.AlphaTests/testOne',
    'ConduitTests.AlphaTests/testTwo',
    'ConduitTests.DeltaTests/testThree',
    'ConduitTests.RouterTests/testFour',
    'ConduitTests.ZebraTests/testFive',
], f'unexpected specifiers: {specifiers}\n{WHY}'

classes, shards = shard.verify_partition(specifiers, check.PARTS)
assert classes == {'ConduitTests.AlphaTests', 'ConduitTests.DeltaTests', 'ConduitTests.RouterTests', 'ConduitTests.ZebraTests'}
assert shards == [
    {'ConduitTests.AlphaTests', 'ConduitTests.ZebraTests'},
    {'ConduitTests.DeltaTests'},
    {'ConduitTests.RouterTests'},
], f'unexpected shard partition: {shards}\n{WHY}'

# 2. End-to-end pack + run with a stub xcrun verifying tar permissions, -XCTest arguments, exit codes, and 0-test guard.
with tempfile.TemporaryDirectory(prefix='xctest-shard-test-') as scratch:
    root = Path(scratch)
    bin_dir = root / 'bin'
    bundle_exec = bin_dir / 'ConduitTests.xctest' / 'Contents' / 'MacOS' / 'ConduitTests'
    bundle_exec.parent.mkdir(parents=True)
    bundle_exec.write_text('#!/bin/sh\nexit 0\n')
    bundle_exec.chmod(0o755)
    preset_file = bin_dir / 'Conduit_ProxyKernel.bundle' / 'Presets' / 'index.json'
    preset_file.parent.mkdir(parents=True)
    preset_file.write_text('[]\n')
    tools = root / 'tools'
    tools.mkdir()
    invoked = root / 'invoked.txt'

    xcrun = tools / 'xcrun'
    xcrun.write_text(f"""#!/bin/sh
if [ "$1" = "swift" ] && [ "$2" = "build" ] && [ "$3" = "--show-bin-path" ]; then
    echo "{bin_dir}"
    exit 0
fi
if [ "$1" = "swift" ] && [ "$2" = "test" ] && [ "$4" = "--list-tests" ]; then
    printf "Listing tests...\\n"
    printf "ConduitTests.AlphaTests/testOne\\n"
    printf "ConduitTests.DeltaTests/testTwo\\n"
    printf "ConduitTests.RouterTests/testThree\\n"
    exit 0
fi
if [ "$1" = "xctest" ]; then
    printf "%s\\n" "$@" > "{invoked}"
    bundle="$4"
    [ -x "$bundle/Contents/MacOS/ConduitTests" ] || {{ echo "missing executable bit"; exit 42; }}
    [ -f "$PACKAGE_RESOURCE_BUNDLE_PATH/Conduit_ProxyKernel.bundle/Presets/index.json" ] || {{ echo "missing resource bundle at PACKAGE_RESOURCE_BUNDLE_PATH"; exit 43; }}
    if [ "${{FAKE_XCTEST_MODE:-pass}}" = "zero" ]; then
        echo "Executed 0 tests, with 0 failures in 0.000 seconds"
        exit 0
    fi
    if [ "${{FAKE_XCTEST_MODE:-pass}}" = "fail" ]; then
        echo "Executed 1 test, with 1 failure in 0.001 seconds"
        exit 1
    fi
    echo "Executed 1 test, with 0 failures in 0.001 seconds"
    exit 0
fi
echo "unexpected xcrun args: $*" >&2
exit 99
""")
    xcrun.chmod(0o755)
    env = {**os.environ, 'PATH': f'{tools}:{os.environ["PATH"]}'}
    archive = root / 'out' / 'test-bundle.tar'

    packed = subprocess.run([sys.executable, str(SCRIPT), 'pack', str(archive), '--min-classes', '3'],
                            env=env, capture_output=True, text=True)
    assert packed.returncode == 0, f'pack failed:\n{packed.stdout}{packed.stderr}\n{WHY}'
    assert archive.is_file(), f'archive not created\n{WHY}'

    # Passing shard 1 (--filter)
    ran = subprocess.run([sys.executable, str(SCRIPT), 'run', str(archive), '--filter', check.PARTS[0]],
                         env=env, capture_output=True, text=True)
    assert ran.returncode == 0, f'run shard 1 failed:\n{ran.stdout}{ran.stderr}\n{WHY}'
    args_seen = invoked.read_text().splitlines()
    assert args_seen[:3] == ['xctest', '-XCTest', 'ConduitTests.AlphaTests'], f'bad xctest args: {args_seen}\n{WHY}'

    # Passing shard 3 (--skip)
    ran3 = subprocess.run([sys.executable, str(SCRIPT), 'run', str(archive), '--skip', check.PARTS[0], '--skip', check.PARTS[1]],
                          env=env, capture_output=True, text=True)
    assert ran3.returncode == 0, f'run shard 3 failed:\n{ran3.stdout}{ran3.stderr}\n{WHY}'
    assert invoked.read_text().splitlines()[:3] == ['xctest', '-XCTest', 'ConduitTests.RouterTests']

    # Failing xctest exits non-zero
    failed = subprocess.run([sys.executable, str(SCRIPT), 'run', str(archive), '--filter', check.PARTS[0]],
                            env={**env, 'FAKE_XCTEST_MODE': 'fail'}, capture_output=True, text=True)
    assert failed.returncode == 1, f'expected exit 1 on test failure, got {failed.returncode}\n{WHY}'

    # 0-test pass is rejected
    zero = subprocess.run([sys.executable, str(SCRIPT), 'run', str(archive), '--filter', check.PARTS[0]],
                          env={**env, 'FAKE_XCTEST_MODE': 'zero'}, capture_output=True, text=True)
    assert zero.returncode != 0 and '0 tests' in zero.stderr, f'0-test pass was not rejected:\n{zero.stdout}{zero.stderr}\n{WHY}'

    # Empty filter match is rejected
    empty = subprocess.run([sys.executable, str(SCRIPT), 'run', str(archive), '--filter', '^NoSuchClass$'],
                           env=env, capture_output=True, text=True)
    assert empty.returncode != 0 and 'matched 0 test classes' in empty.stderr, f'empty filter was not rejected\n{WHY}'

print('PASS: xctest-shard.py packs, partitions, preserves permissions, runs shards, and rejects empty/0-test runs')
