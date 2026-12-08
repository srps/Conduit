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


def scan(source):
    """(handlers that are `@unchecked Sendable`, count of unsafe context bindings) in one file's text."""
    code = strip_comments_and_strings(source)
    declarations = [
        (m.group('name').split('.')[-1], m.group('inherits'), code.count('\n', 0, m.start()) + 1)
        for m in DECLARATION.finditer(code)
    ]
    handlers = {name for name, inherits, _ in declarations if inherited_names(inherits) & HANDLER_PROTOCOLS}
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
    for path in sorted(kernel.rglob('*.swift')):
        relative = path.relative_to(kernel).as_posix()
        seen.add(relative)
        text = path.read_text()
        unchecked, bindings = scan(text)
        assumes = unhopped_assumes(strip_comments_and_strings(text))
        allowed_assumes = unhopped.get(relative, 0)
        if len(assumes) > allowed_assumes:
            problems.append(
                f'{KERNEL.as_posix()}/{relative}: assumeIsolated() with no .hop(to:) directly before it '
                f'(lines {", ".join(str(line) for line in assumes)}), {allowed_assumes} allowed; it traps in release '
                'builds when the future completes on another loop, so write future.hop(to: loop).assumeIsolated()'
            )
        elif len(assumes) < allowed_assumes:
            problems.append(f'{relative}: has {len(assumes)} unhopped assumeIsolated() calls; lower UNHOPPED_ASSUMES from {allowed_assumes}')
        allowed = unconverted.get(relative, set())
        for name, line in sorted(unchecked.items(), key=lambda item: item[1]):
            if name not in allowed:
                problems.append(
                    f'{KERNEL.as_posix()}/{relative}:{line}: channel handler {name} is @unchecked Sendable; '
                    'drop the conformance, add it with ChannelPipeline.addHandler(building:), and attach '
                    'cross-loop completions with future.hop(to: context.eventLoop).assumeIsolated()'
                )
        for name in sorted(allowed - set(unchecked)):
            problems.append(f'{relative}: {name} is no longer an @unchecked Sendable handler; remove it from UNCONVERTED_HANDLERS')
        limit = unsafe_bindings.get(relative, 0)
        if len(bindings) > limit:
            lines = ', '.join(str(line) for line in bindings)
            problems.append(
                f'{KERNEL.as_posix()}/{relative}: {len(bindings)} nonisolated(unsafe) context or handler bindings '
                f'(lines {lines}), {limit} allowed; use context.loopBound or NIOLoopBoundBox, which trap off-loop'
            )
        elif len(bindings) < limit:
            problems.append(
                f'{relative}: has {len(bindings)} nonisolated(unsafe) context bindings; lower UNSAFE_CONTEXT_BINDINGS from {limit}'
            )
    for relative in sorted((set(unconverted) | set(unsafe_bindings) | set(unhopped)) - seen):
        problems.append(f'{relative}: listed but not under {KERNEL.as_posix()}')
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
            problems.add(
                f'{KERNEL.as_posix()}/{where}:{match.group("line")}: {match.group("text")}; '
                'a loop-confined value crosses to another isolation: hop back with '
                'future.hop(to: loop).assumeIsolated() or carry it in a NIOLoopBound'
            )
    if require_canary and not canary_seen:
        problems.add(
            f'{KERNEL.as_posix()}/{CANARY}: its capture warning is missing from the build log, so the log cannot show a '
            'missed hop: build from clean (no cached build products), or find the diagnostic this toolchain reports instead'
        )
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
    for problem in problems:
        print(f'FAIL: {problem}', file=sys.stderr)
    if problems:
        sys.exit(1)
    print('PASS: no new @unchecked Sendable channel handler or unsafe context binding in ProxyKernel'
          + (', and no concurrency warning in the build log' if log is not None else ''))
