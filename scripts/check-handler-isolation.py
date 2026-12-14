#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check that ProxyKernel's NIO channel handlers stay confined to their event loop (#352).

A channel handler's mutable state belongs to its channel's loop. Declared
`@unchecked Sendable`, a handler can be captured by a completion that runs on
another loop and the compiler says nothing; that was the race in cc3a4d3 and
#352. A handler that is not `Sendable` cannot be captured that way silently,
so this gate holds three lines:

1. No type in Sources/ProxyKernel that conforms to a NIO channel handler
   protocol is `@unchecked Sendable`, in its declaration or in an extension.
   UNCONVERTED_HANDLERS lists the handlers not migrated yet.
2. No `nonisolated(unsafe)` binding carries a `ChannelHandlerContext` or a
   handler past the compiler: a binding named like a context (`ctx`,
   `context`, `capturedCtx`) or initialised from one or from `self`.
   UNSAFE_CONTEXT_BINDINGS holds the count each unconverted file still has.
   Use `context.loopBound` or `NIOLoopBoundBox` instead: both trap off-loop.
3. With --build-log, no `SendableClosureCaptures` warning (or another group in
   CONCURRENCY_GROUPS), and no ungrouped warning that a type does not conform
   to `Sendable`, points into Sources/ProxyKernel. NIO's callback APIs are
   `@preconcurrency`, so the compiler reports a non-Sendable handler captured
   by `whenComplete`, or passed to `addHandler(_:)`, as a warning even in
   Swift 6 mode, and neither `-warnings-as-errors` nor
   `-Werror SendableClosureCaptures` promotes it (Swift 6.4.2). This line is
   what makes that warning fail the build. The log must come from a clean
   build: an incremental build does not recompile an unchanged file and so
   does not repeat its warnings.

4. Every `.assumeIsolated()` in Sources/ProxyKernel directly follows a
   `.hop(to:)`, so it cannot trap: the hop has already put the callback on that
   loop. `assumeIsolated()` traps in release builds too, and a trap ends the
   app that serves the machine's proxy and DNS. UNHOPPED_ASSUMES holds the
   count each file may have without the hop, each one reviewed.
5. With --build-log, the canary in Support/HandlerIsolationCanary.swift must be
   warned. Without it the log came from an incremental build, or the toolchain
   stopped reporting the capture, and line 3 would pass everything.

The lists only shrink: an entry whose handler is converted, or a count higher
than the file has, fails as stale.

A handler whose `@unchecked Sendable` is written in an extension in another
file is caught there: handler types are collected across the whole kernel first.

Blind spots. A handler that conforms through a typealias or a local protocol
that refines a NIO one is not recognised. A `nonisolated(unsafe)` binding with
an unrelated name and a computed initialiser is not seen. Comments and string
literals are skipped by a small scanner, not by the compiler.

Usage: check-handler-isolation.py [--build-log LOG] [ROOT]
"""
import re
import sys
from pathlib import Path

KERNEL = Path('Sources') / 'ProxyKernel'

HANDLER_PROTOCOLS = {
    'ChannelHandler', '_ChannelInboundHandler', '_ChannelOutboundHandler',
    'ChannelInboundHandler', 'ChannelOutboundHandler', 'ChannelDuplexHandler',
    'RemovableChannelHandler', 'ByteToMessageDecoder', 'WriteObservingByteToMessageDecoder',
    'NIOSingleStepByteToMessageDecoder', 'MessageToByteEncoder',
}

# Handlers still `@unchecked Sendable`, by file under Sources/ProxyKernel.
UNCONVERTED_HANDLERS = {
    'Network/LocalDNSForwarder.swift': {'DNSUDPHandler', 'DNSTCPHandler', 'UDPResponseCollector'},
    'Network/UpstreamProber.swift': {'UpstreamProxyProbeHandler'},
    'Proxy/CONNECTHandler.swift': {'RawConnectHandshakeHandler'},
    'Proxy/ConnectionPool.swift': {'HTTPExchangeHandler'},
    'Proxy/HTTPForwarding.swift': {'HTTPResponseClientWritabilityObserver'},
    'Proxy/HTTPProxyHandler.swift': {'HTTPProxyHandler', 'HTTPUpgradeResponseRelay', 'DirectTunnelRelay'},
    'Proxy/LocalProxyServer.swift': {'ClientIPFilter'},
    'Proxy/SOCKS5Server.swift': {'SOCKS5Handler', 'SOCKSTunnelRelay'},
    'Proxy/TransparentTCPProxy.swift': {'SNIInterceptHandler'},
    'Proxy/TunnelDNSResponder.swift': {'TunnelDNSHandler'},
    'Proxy/TunnelForwarder.swift': {'ProxiedTunnelClientHandler', 'DirectTunnelClientHandler', 'TunnelPeerRelay'},
    'Proxy/TunnelRelayHandler.swift': {'TunnelRelayHandler'},
}

# `nonisolated(unsafe)` context or handler bindings each unconverted file still has.
UNSAFE_CONTEXT_BINDINGS = {
    'Network/UpstreamProber.swift': 1,
    'Proxy/CONNECTHandler.swift': 5,
    'Proxy/ConnectionPool.swift': 5,
    'Proxy/HTTPProxyHandler.swift': 8,
    'Proxy/SOCKS5Server.swift': 4,
    'Proxy/TransparentTCPProxy.swift': 3,
}

# `.assumeIsolated()` calls with no `.hop(to:)` directly before them, by file. Each needs a reason a reviewer accepted.
UNHOPPED_ASSUMES = {}

CANARY = 'Support/HandlerIsolationCanary.swift'

DESIGN = 'docs/design-loop-confined-handlers.md'
DECISION = 'docs/decisions/0056-loop-confined-channel-handlers.md'

# Why each rule exists, and where its reasoning is recorded. Every failure prints these, so the agent or person who hits
# it can fix it cleanly, and can tell when the rule no longer serves its intent.
WHY = {
    'unchecked-handler': (
        "`@unchecked Sendable` tells the compiler a handler's author will always hop back to the handler's loop. "
        "Twice someone did not: the pool's streamed finish (cc3a4d3) and the direct response (#352), whose race sat "
        "in a red sanitizer soak for two weeks. A handler that is not Sendable makes the compiler warn at the capture "
        "instead, and this gate fails on that warning.",
        f'{DESIGN}#intent; {DECISION}'),
    'unsafe-binding': (
        "`nonisolated(unsafe)` carries a context or a handler into a closure that may run on another loop, past every "
        "compiler check; it is how the #352 race compiled silently. `context.loopBound` and `NIOLoopBound` carry the "
        "same value and trap off-loop instead.",
        f'{DESIGN}#steering-rules (rule 4); {DECISION}'),
    'unhopped-assume': (
        "`assumeIsolated()` traps in release builds when it runs off its loop. A trap ends the app, which nothing "
        "relaunches, and the Mac then has no network: the system proxy and DNS point at 127.0.0.1 ports nobody serves. "
        "Directly after `.hop(to:)` the trap cannot fire, because the hop has already moved the callback there.",
        f'{DESIGN}#steering-rules (rule 3); {DECISION} (Consequences)'),
    'capture-warning': (
        "NIO's callback APIs are `@preconcurrency`, so the compiler reports a non-Sendable value captured by a "
        "completion that may run on another loop as a warning, never an error, under every flag tried on Swift 6.4.2. "
        "This gate is what makes that warning fail the build.",
        f'{DESIGN}#intent; {DECISION}'),
    'canary': (
        "The gate reads warnings from the build log. An incremental build does not repeat warnings for unchanged files, "
        "and a toolchain can rename or drop the diagnostic; either way the gate would pass everything. The canary is a "
        "capture that must always be warned, so a blind gate fails instead.",
        f'{DESIGN}#gate-blind-spots; {DECISION} (Consequences)'),
    'stale-allowlist': (
        "The allowlists hold code not migrated yet and only shrink, so the migration cannot stall with an entry nobody "
        "needs. The last unit deletes them (#361).",
        f'{DESIGN}#the-migration'),
}

CHANGE_THE_RULE = (
    f'These rules serve the intent in {DESIGN}#intent. If one no longer does (for example NIO makes these captures '
    'compile errors, or a better mechanism exists), change the rule, this script and decision 0056 together, through '
    'a new decision record if 0056 is accepted. Do not get past a rule with an allowlist entry, `@unchecked Sendable` '
    'or `@preconcurrency import`.'
)


def problem(rule, what, fix):
    why, see = WHY[rule]
    return f'[{rule}] {what}\n  fix: {fix}\n  why: {why}\n  see: {see}'

CONCURRENCY_GROUPS = {'SendableClosureCaptures', 'SendingRisksDataRace', 'SendingClosureRisksDataRace'}

DECLARATION = re.compile(
    r'\b(?P<kind>class|struct|enum|actor|extension)\s+(?P<name>[A-Za-z_][\w.]*)\s*(?:<[^{>]*>)?\s*:(?P<inherits>[^{]*)\{'
)
UNSAFE_BINDING = re.compile(
    r'\bnonisolated\s*\(\s*unsafe\s*\)\s*(?:let|var)\s+(?P<name>[A-Za-z_]\w*)\s*(?::[^=\n]*)?=\s*(?P<value>[^\n]*)'
)
CONTEXT_NAME = re.compile(r'(ctx|context)', re.IGNORECASE)
ANSI = re.compile(r'\x1b\[[0-9;]*m|\x1b\]8;;[^\x1b\x07]*(?:\x1b\\|\x07)')
LOG_WARNING = re.compile(r'^(?P<path>/\S+?\.swift):(?P<line>\d+):\d+: warning: (?P<text>.*?)\s*(?:\[#(?P<group>\w+)\])?\s*$')
UNGROUPED_SENDABLE = re.compile(r"conforms? to (?:the )?'Sendable'")


def strip_comments_and_strings(text):
    """`text` with comments and string literal bodies blanked, newlines kept."""
    out = []
    i, n = 0, len(text)
    while i < n:
        two = text[i:i + 2]
        if two == '//':
            end = text.find('\n', i)
            end = n if end == -1 else end
            out.append(' ' * (end - i))
            i = end
        elif two == '/*':
            depth, j = 1, i + 2
            while j < n and depth:
                if text[j:j + 2] == '/*':
                    depth, j = depth + 1, j + 2
                elif text[j:j + 2] == '*/':
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(''.join(c if c == '\n' else ' ' for c in text[i:j]))
            i = j
        elif text[i] == '"' or (text[i] == '#' and re.match(r'#+"', text[i:])):
            hashes = len(text[i:]) - len(text[i:].lstrip('#'))
            quote = '"""' if text[i + hashes:i + hashes + 3] == '"""' else '"'
            close = quote + '#' * hashes
            j = i + hashes + len(quote)
            while j < n and not text.startswith(close, j):
                if hashes == 0 and text[j] == '\\':
                    j += 1
                elif quote == '"' and text[j] == '\n':
                    break
                j += 1
            j = min(n, j + len(close))
            out.append(''.join(c if c == '\n' else ' ' for c in text[i:j]))
            i = j
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def inherited_names(inherits):
    return {part.strip().split()[-1].split('.')[-1] for part in inherits.split('where')[0].split(',') if part.strip()}


def unhopped_assumes(code):
    """Lines of `.assumeIsolated()` calls whose receiver is not a `.hop(to: …)` call."""
    lines = []
    for m in re.finditer(r'\.\s*assumeIsolated\s*\(', code):
        i = m.start() - 1
        while i >= 0 and code[i].isspace():
            i -= 1
        hopped = False
        if i >= 0 and code[i] == ')':
            depth, j = 0, i
            while j >= 0:
                if code[j] == ')':
                    depth += 1
                elif code[j] == '(':
                    depth -= 1
                    if depth == 0:
                        break
                j -= 1
            hopped = j > 0 and re.search(r'\.\s*hop\s*$', code[:j]) is not None and code[j + 1:i].lstrip().startswith('to:')
        if not hopped:
            lines.append(code.count('\n', 0, m.start()) + 1)
    return lines


def declarations_in(code):
    return [
        (m.group('name').split('.')[-1], m.group('inherits'), code.count('\n', 0, m.start()) + 1)
        for m in DECLARATION.finditer(code)
    ]


def handler_names(code):
    """Types this file declares, or extends, as conforming to a NIO handler protocol."""
    return {name for name, inherits, _ in declarations_in(code) if inherited_names(inherits) & HANDLER_PROTOCOLS}


def scan(source, handlers=None):
    """(handlers that are `@unchecked Sendable`, count of unsafe context bindings) in one file's text. `handlers` are
    the handler types of the whole kernel, so a conformance written in an extension in another file is still seen."""
    code = strip_comments_and_strings(source)
    declarations = declarations_in(code)
    handlers = handler_names(code) if handlers is None else handlers
    unchecked = {
        name: line for name, inherits, line in declarations
        if name in handlers and re.search(r'@unchecked\s+Sendable', inherits)
    }
    bindings = []
    for m in UNSAFE_BINDING.finditer(code):
        value = m.group('value').strip()
        if CONTEXT_NAME.search(m.group('name')) or value == 'self' or re.fullmatch(r'\w*(?:ctx|context)\w*', value, re.IGNORECASE):
            bindings.append(code.count('\n', 0, m.start()) + 1)
    return unchecked, bindings


def check_sources(root, unconverted=None, unsafe_bindings=None, unhopped=None):
    unconverted = UNCONVERTED_HANDLERS if unconverted is None else unconverted
    unsafe_bindings = UNSAFE_CONTEXT_BINDINGS if unsafe_bindings is None else unsafe_bindings
    unhopped = UNHOPPED_ASSUMES if unhopped is None else unhopped
    problems = []
    kernel = root / KERNEL
    seen = set()
    texts = {path: path.read_text() for path in sorted(kernel.rglob('*.swift'))}
    handlers = set().union(*(handler_names(strip_comments_and_strings(text)) for text in texts.values()))
    for path, text in texts.items():
        relative = path.relative_to(kernel).as_posix()
        seen.add(relative)
        unchecked, bindings = scan(text, handlers)
        assumes = unhopped_assumes(strip_comments_and_strings(text))
        allowed_assumes = unhopped.get(relative, 0)
        if len(assumes) > allowed_assumes:
            problems.append(problem(
                'unhopped-assume',
                f'{KERNEL.as_posix()}/{relative}: assumeIsolated() with no .hop(to:) directly before it '
                f'(lines {", ".join(str(line) for line in assumes)}), {allowed_assumes} allowed',
                'write future.hop(to: owningLoop).assumeIsolated(). If the future is provably created on that loop in the '
                'same function, add the hop anyway (it is free on the same loop); count it in UNHOPPED_ASSUMES only with '
                'a reason a reviewer accepts'))
        elif len(assumes) < allowed_assumes:
            problems.append(problem(
                'stale-allowlist', f'{relative}: has {len(assumes)} unhopped assumeIsolated() calls, {allowed_assumes} allowed',
                f'lower UNHOPPED_ASSUMES for {relative} to {len(assumes)}'))
        allowed = unconverted.get(relative, set())
        for name, line in sorted(unchecked.items(), key=lambda item: item[1]):
            if name not in allowed:
                problems.append(problem(
                    'unchecked-handler',
                    f'{KERNEL.as_posix()}/{relative}:{line}: channel handler {name} is @unchecked Sendable',
                    'drop the conformance; build the handler on its channel\'s loop with '
                    'ChannelPipeline.addHandler(building:); attach a completion that may run elsewhere with '
                    'future.hop(to: context.eventLoop).assumeIsolated(); carry state off the loop in NIOLoopBound'))
        for name in sorted(allowed - set(unchecked)):
            problems.append(problem(
                'stale-allowlist', f'{relative}: {name} is no longer an @unchecked Sendable handler',
                f'remove {name} from UNCONVERTED_HANDLERS'))
        limit = unsafe_bindings.get(relative, 0)
        if len(bindings) > limit:
            lines = ', '.join(str(line) for line in bindings)
            problems.append(problem(
                'unsafe-binding',
                f'{KERNEL.as_posix()}/{relative}: {len(bindings)} nonisolated(unsafe) context or handler bindings '
                f'(lines {lines}), {limit} allowed',
                'capture context.loopBound, or NIOLoopBound(handler, eventLoop:), and read .value only on that loop, '
                'inside eventLoop.execute or a hopped completion'))
        elif len(bindings) < limit:
            problems.append(problem(
                'stale-allowlist', f'{relative}: has {len(bindings)} nonisolated(unsafe) context bindings, {limit} allowed',
                f'lower UNSAFE_CONTEXT_BINDINGS for {relative} to {len(bindings)}'))
    for relative in sorted((set(unconverted) | set(unsafe_bindings) | set(unhopped)) - seen):
        problems.append(problem(
            'stale-allowlist', f'{relative}: listed but not under {KERNEL.as_posix()}',
            'remove the entry, or rename it to where the file moved'))
    return problems


def check_build_log(log_text, kernel_marker=f'/{KERNEL.as_posix()}/', require_canary=True):
    problems = set()
    canary_seen = False
    for raw in log_text.splitlines():
        match = LOG_WARNING.match(ANSI.sub('', raw).strip())
        if not match or kernel_marker not in match.group('path'):
            continue
        group = match.group('group')
        if group in CONCURRENCY_GROUPS or (group is None and UNGROUPED_SENDABLE.search(match.group('text'))):
            where = match.group('path').split(kernel_marker, 1)[1]
            if where == CANARY:
                canary_seen = True
                continue
            problems.add(problem(
                'capture-warning',
                f'{KERNEL.as_posix()}/{where}:{match.group("line")}: {match.group("text")}',
                'the captured value belongs to one loop and the closure may run on another: hop the future to the '
                'owning loop and attach with .assumeIsolated(), or carry the value in NIOLoopBound; build a handler '
                'on its loop with addHandler(building:) rather than passing a finished one across'))
    if require_canary and not canary_seen:
        problems.add(problem(
            'canary',
            f'{KERNEL.as_posix()}/{CANARY}: its capture warning is missing from the build log',
            'pass the log of a clean build (no cached build products). If the build was clean, this toolchain reports '
            'the capture differently: find the new diagnostic and teach LOG_WARNING and CONCURRENCY_GROUPS to read it; '
            'if it is now an error, the warning layer is no longer needed and the rule can change'))
    return sorted(problems)


if __name__ == '__main__':
    arguments = sys.argv[1:]
    log = None
    if '--build-log' in arguments:
        index = arguments.index('--build-log')
        log = Path(arguments[index + 1])
        del arguments[index:index + 2]
    root = Path(arguments[0] if arguments else Path(__file__).resolve().parent.parent)
    problems = check_sources(root)
    if log is not None:
        problems += check_build_log(log.read_text(errors='replace'))
    for found in problems:
        print(f'FAIL {found}', file=sys.stderr)
    if problems:
        print(f'\n{CHANGE_THE_RULE}', file=sys.stderr)
        sys.exit(1)
    print('PASS: no new @unchecked Sendable channel handler or unsafe context binding in ProxyKernel'
          + (', and no concurrency warning in the build log' if log is not None else ''))
