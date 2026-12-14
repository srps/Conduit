#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""ProxyKernel import and Process fence. Run after `swift build`.

The compiler does the parsing, so no Swift syntax can hide code from it:

- Imports: `swiftc -frontend -emit-imported-modules` lists each file's
  imports with `#if` evaluated, once per configuration SwiftPM builds.
- Process: `Sources/ProxyKernel/Support/ProcessUnavailable.swift` makes an
  unqualified `Process` a compile error. A qualified `Foundation.Process`
  still compiles, so the built kernel object must not reference NSTask.

A file the compiler cannot parse fails. Needs `xcrun` (set DEVELOPER_DIR).
Usage: check-kernel-imports.py [SOURCE_DIR] [--configuration debug|release]
                               [--runtime-events DIR] [--objects OBJECT...]
Without --objects, checks the kernel object of that configuration's build.
--runtime-events replaces Sources/RuntimeEvents as the Foundation-only directory;
test-kernel-imports.py uses it for fixtures.
"""
import subprocess
import sys
from pathlib import Path

DECISION = 'docs/decisions/0005-kernel-import-fence.md'
KERNEL_RULES = 'Sources/ProxyKernel/AGENTS.md'

# Why each rule exists, and where its reasoning is recorded. Every failure prints these, so whoever hits it can fix it
# cleanly, or see that the rule no longer serves its intent.
WHY = {
    'kernel-import': (
        "ProxyKernel holds the proxy, routing and DNS logic that pm-proxy, pm-sim and the tests run headless. Apple "
        "frameworks belong in ProxyAuth, ProxyPAC or PlatformMac behind a protocol with a fake, so the kernel has no "
        "machine side effect to stub. SwiftPM cannot hide a system framework, so `import Security` in the kernel "
        "compiles; review alone had already let the rule drift until the documents disagreed on it (#77).",
        f'{DECISION}; {KERNEL_RULES}'),
    'runtime-events-import': (
        "RuntimeEvents holds typed domain event values that the kernel, the bridge and the runtime all depend on, with "
        "no commands, transport or runtime ownership. An Apple framework still compiles there, so the compiler's import "
        "list is the only thing that keeps it Foundation-only.",
        'docs/decisions/0031-incremental-runtime-development-single-activation.md (Decision, carried from 0013); '
        'AGENTS.md (Layout)'),
    'kernel-process': (
        "The kernel has no machine side effects: running a process is one, and pm-proxy promises agents and CI that it "
        "never touches the host. ProcessUnavailable.swift makes an unqualified `Process` a compile error; a qualified "
        "`Foundation.Process` still compiles, so the built object is the last place to catch it.",
        f'{DECISION}; {KERNEL_RULES}; Sources/ProxyKernel/Support/ProcessUnavailable.swift'),
    'unparseable': (
        "The fence reads imports from the compiler. A file it cannot parse yields no import list, so passing it would "
        "let any import in that file through.",
        f'{DECISION} (Invariants and verification)'),
    'fence-inputs': (
        "The fence must see what the build sees: every source file, under the same compilation conditions, and the "
        "kernel object the build produced. Without them it would pass having checked nothing.",
        f'{DECISION} (Invariants and verification)'),
}

CHANGE_THE_RULE = (
    f'These rules serve decision 0005 ({DECISION}). If one no longer does, for example the kernel must import a new '
    'NIO product or Linux portability returns, change the allowlist, this script and its record together (a new '
    'decision record, since 0005 is accepted). Do not get past the fence with a re-export, a typealias or a '
    'conditional import.'
)


def problem(rule, what, fix):
    why, see = WHY[rule]
    return f'[{rule}] {what}\n  fix: {fix}\n  why: {why}\n  see: {see}'


def stop(rule, what, fix):
    sys.exit(f'FAIL {problem(rule, what, fix)}\n\n{CHANGE_THE_RULE}')


repository = Path(__file__).resolve().parent.parent
arguments = sys.argv[1:]
objects = None
configuration = 'debug'
runtime_events_root = repository / 'Sources' / 'RuntimeEvents'
if '--objects' in arguments:
    split = arguments.index('--objects')
    arguments, objects = arguments[:split], [Path(o) for o in arguments[split + 1:]]
if '--configuration' in arguments:
    split = arguments.index('--configuration')
    configuration = arguments[split + 1]
    del arguments[split:split + 2]
if '--runtime-events' in arguments:
    split = arguments.index('--runtime-events')
    runtime_events_root = Path(arguments[split + 1])
    del arguments[split:split + 2]
root = Path(arguments[0]) if arguments else repository / 'Sources' / 'ProxyKernel'
files = sorted(root.rglob('*.swift'))
if not files:
    stop('fence-inputs', f'No Swift sources found in {root}', 'pass the kernel source directory, or run from the repository')

# The NIO products ProxyKernel links in Package.swift, by name: a prefix
# match would admit NIOTransportServices, which brings in Network.
# `RuntimeEvents` is the Foundation-only typed event module (decision 0013).
allowed = {
    'Foundation', 'Dispatch', 'Darwin', 'Glibc', 'ConduitShared', 'RuntimeEvents',
    'NIOCore', 'NIOPosix', 'NIOHTTP1', 'NIOConcurrencyHelpers',
}
# The compilation conditions of SwiftPM's debug and release builds, in the
# package's Swift 6 language mode.
configurations = {
    'debug': ['-D', 'SWIFT_PACKAGE', '-D', 'DEBUG'],
    'release': ['-D', 'SWIFT_PACKAGE'],
}
if '.define(' in (repository / 'Package.swift').read_text():
    stop('fence-inputs', 'Package.swift defines compilation conditions the fence does not pass to the compiler',
         'add each condition to `configurations` in this script, per build configuration it applies to')

# `RuntimeEvents` is Foundation-only (decision 0013): it has no first-party or NIO
# dependency, and an Apple framework such as Security would still compile, so the
# compiler's import list is what keeps it that way.
runtime_events = sorted(runtime_events_root.rglob('*.swift'))
if not runtime_events:
    stop('fence-inputs', f'No Swift sources found in {runtime_events_root}',
         'pass the RuntimeEvents source directory with --runtime-events, or run from the repository')
fences = [('ProxyKernel', files, allowed, 'kernel-import',
           'move the code that needs it into ProxyAuth, ProxyPAC or PlatformMac behind a protocol the kernel declares, '
           'with a fake in PlatformFakes.swift; a NIO product the kernel links in Package.swift goes in `allowed`'),
          ('RuntimeEvents', runtime_events, {'Foundation'}, 'runtime-events-import',
           'keep the value Foundation-only and do the work that needs the module in its consumer, such as '
           'ProxyControlBridge for wire values or the kernel for NIO')]

problems = []
for label, group, permitted, rule, fix in fences:
    for file in group:
        for name, defines in configurations.items():
            command = ['xcrun', 'swiftc', '-frontend', '-emit-imported-modules', '-swift-version', '6',
                       *defines, '-o', '-', str(file)]
            result = subprocess.run(command, capture_output=True, text=True)
            if result.returncode != 0:
                problems.append(problem('unparseable', f'{file}: the compiler could not parse it ({name})\n'
                                        f'{result.stderr.rstrip()}', 'fix the syntax error the compiler reports'))
                continue
            for module in result.stdout.split():
                if module not in permitted:
                    problems.append(problem(rule, f'{file}: forbidden {label} import ({name}): {module}', fix))

if objects is None:
    bin_path = subprocess.run(['xcrun', 'swift', 'build', '-c', configuration, '--show-bin-path'], cwd=repository,
                              capture_output=True, text=True, check=True).stdout.strip()
    objects = [Path(bin_path) / 'ProxyKernel.o'] + sorted(Path(bin_path).glob('ProxyKernel.build/*.o'))
    objects = [o for o in objects if o.exists()]
    if not objects:
        stop('fence-inputs', f'No ProxyKernel object files under {bin_path}',
             f'run `swift build -c {configuration}` first, or pass the objects with --objects')
for obj in objects:
    undefined = subprocess.run(['nm', '-u', str(obj)], capture_output=True, text=True, check=True).stdout
    if '_OBJC_CLASS_$_NSTask' in undefined.split():
        problems.append(problem(
            'kernel-process', f'{obj}: the kernel references Foundation.Process (NSTask)',
            'declare a protocol in the kernel for what the process does and implement it in PlatformMac, with a fake '
            'in PlatformFakes.swift'))

for found in problems:
    print(f'FAIL {found}', file=sys.stderr)
if problems:
    print(f'\n{CHANGE_THE_RULE}', file=sys.stderr)
    sys.exit(1)
print(f'Kernel import/Process fence passed ({len(files)} Swift files, {len(objects)} object files; '
      f'{len(runtime_events)} RuntimeEvents files limited to Foundation)')
