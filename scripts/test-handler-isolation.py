#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for check-handler-isolation.py: each is one file standing in for
Sources/ProxyKernel, checked against empty allowlists unless it gives its own.
The expected text names the line that must fire, so a fixture cannot pass by
failing for another reason."""
import importlib.util
import sys
import tempfile
from pathlib import Path

spec = importlib.util.spec_from_file_location('check', Path(__file__).with_name('check-handler-isolation.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

UNCHECKED = 'is @unchecked Sendable'
BINDING = 'nonisolated(unsafe) context or handler bindings'

# The #352 shape: the handler is `@unchecked Sendable`, so the client's write future may capture it.
BUG_352 = '''
final class DirectHTTPResponseForwarder: ChannelInboundHandler, @unchecked Sendable {
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        clientChannel.writeAndFlush(end).whenComplete { _ in self.backpressure?.complete() }
    }
}
'''
CONVERTED = '''
/// Not `@unchecked Sendable` any more.
package final class DirectHTTPResponseForwarder: ChannelInboundHandler {
    package func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        written.hop(to: context.eventLoop).assumeIsolated().whenComplete { _ in self.backpressure?.complete() }
    }
}
'''

source_cases = [
    ('the #352 shape', BUG_352, {}, {}, UNCHECKED),
    ('the converted forwarder', CONVERTED, {}, {}, None),
    ('an allowlisted handler', BUG_352, {'F.swift': {'DirectHTTPResponseForwarder'}}, {}, None),
    ('a stale handler entry', CONVERTED, {'F.swift': {'DirectHTTPResponseForwarder'}}, {}, 'from UNCONVERTED_HANDLERS'),
    ('a declaration over several lines',
     'private final class H:\n    ChannelDuplexHandler,\n    RemovableChannelHandler,\n    @unchecked Sendable\n{\n}\n', {}, {}, UNCHECKED),
    ('a module-qualified protocol', 'final class H: NIOCore.ChannelInboundHandler, @unchecked Sendable {}\n', {}, {}, UNCHECKED),
    ('the conformance in an extension',
     'final class H: ChannelInboundHandler {}\nextension H: @unchecked Sendable {}\n', {}, {}, UNCHECKED),
    ('a byte decoder', 'struct D: ByteToMessageDecoder, @unchecked Sendable {}\n', {}, {}, UNCHECKED),
    ('a generic handler', 'final class H<T: Sendable>: ChannelInboundHandler, @unchecked Sendable {}\n', {}, {}, UNCHECKED),
    ('a lock-guarded class that is no handler', 'final class Pool: @unchecked Sendable {}\n', {}, {}, None),
    ('a Sendable handler with no state', 'final class H: ChannelInboundHandler, Sendable {}\n', {}, {}, None),
    ('the shape in a comment and a string',
     '// final class H: ChannelInboundHandler, @unchecked Sendable {}\nlet s = "nonisolated(unsafe) let ctx = context"\n', {}, {}, None),
    ('an unsafe ctx binding', 'func f() {\n    nonisolated(unsafe) let ctx = context\n}\n', {}, {}, BINDING),
    ('an unsafe context binding', 'func f() {\n    nonisolated(unsafe) let context = context\n}\n', {}, {}, BINDING),
    ('an unsafe handler binding', 'func f() {\n    nonisolated(unsafe) let handler = self\n}\n', {}, {}, BINDING),
    ('an unsafe binding of a renamed context', 'func f() {\n    nonisolated(unsafe) let c = clientContext\n}\n', {}, {}, BINDING),
    ('an unsafe binding of something else', 'func f() {\n    nonisolated(unsafe) var elapsed: TimeInterval = 0\n}\n', {}, {}, None),
    ('an allowed binding count', 'nonisolated(unsafe) let ctx = context\n', {}, {'F.swift': 1}, None),
    ('one binding more than allowed', 'nonisolated(unsafe) let ctx = context\nnonisolated(unsafe) let ctx = context\n', {}, {'F.swift': 1}, BINDING),
    ('a stale binding count', 'let x = 1\n', {}, {'F.swift': 1}, 'lower UNSAFE_CONTEXT_BINDINGS'),
    ('an entry for a missing file', None, {'Gone.swift': {'H'}}, {}, 'listed but not under'),
    ('the conformance in an extension in another file',
     {'Handler.swift': 'final class H: ChannelInboundHandler {}\n', 'H+Sendable.swift': 'extension H: @unchecked Sendable {}\n'},
     {}, {}, 'H+Sendable.swift:1: channel handler H is @unchecked Sendable'),
    ('a lock-guarded class extended in another file',
     {'Pool.swift': 'final class Pool {}\n', 'Pool+Sendable.swift': 'extension Pool: @unchecked Sendable {}\n'}, {}, {}, None),
    ('assumeIsolated with no hop', 'func f() {\n    written.assumeIsolated().whenComplete { _ in }\n}\n', {}, {}, 'no .hop(to:) directly before'),
    ('assumeIsolated after a hop over lines',
     'func f() {\n    written\n        .hop(to: context.eventLoop)\n        .assumeIsolated()\n        .whenComplete { _ in }\n}\n', {}, {}, None),
    ('assumeIsolated after a hop to a computed loop',
     'func f() {\n    written.hop(to: loop(for: channel)).assumeIsolated().whenComplete { _ in }\n}\n', {}, {}, None),
    ('assumeIsolated after another call', 'func f() {\n    written.map { 1 }.assumeIsolated().whenComplete { _ in }\n}\n', {}, {}, 'no .hop(to:) directly before'),
    ('an event loop assumed', 'func f() {\n    context.eventLoop.assumeIsolated().execute { }\n}\n', {}, {}, 'no .hop(to:) directly before'),
]

CAPTURE = ("/w/Sources/ProxyKernel/Proxy/HTTPProxyHandler.swift:1706:17: \x1b[1;33mwarning: \x1b[1;39mcapture of 'self' with "
           "non-Sendable type 'DirectHTTPResponseForwarder' in a '@Sendable' closure\x1b[0;0m "
           "[#\x1b]8;;https://docs.swift.org/compiler/documentation/diagnostics/sendable-closure-captures\x1b\\"
           "SendableClosureCaptures\x1b]8;;\x1b\\]")
CANARY_LINE = ("/w/Sources/ProxyKernel/Support/HandlerIsolationCanary.swift:14:29: warning: capture of 'state' with "
               "non-Sendable type 'HandlerIsolationCanaryState' in a '@Sendable' closure [#SendableClosureCaptures]")
log_cases = [
    ('the compiler warning for the #352 shape', CAPTURE, 'HTTPProxyHandler.swift:1706'),
    ('the same warning without colour',
     "/w/Sources/ProxyKernel/A.swift:3:1: warning: capture of 'self' with non-Sendable type 'H' in a '@Sendable' closure [#SendableClosureCaptures]",
     'A.swift:3'),
    ('a handler passed to addHandler(_:)',
     "/w/Sources/ProxyKernel/A.swift:9:5: warning: type 'DNSUDPHandler' does not conform to the 'Sendable' protocol", 'A.swift:9'),
    ('an implicit capture',
     "/w/Sources/ProxyKernel/A.swift:7:2: warning: implicit capture of 'handler' requires that 'H' conforms to 'Sendable'", 'A.swift:7'),
    ('the warning in another target',
     "/w/Sources/pm-sim/A.swift:3:1: warning: capture of 'self' with non-Sendable type 'H' in a '@Sendable' closure [#SendableClosureCaptures]",
     None),
    ('a warning of another group', "/w/Sources/ProxyKernel/A.swift:3:1: warning: immutable value 'x' was never used [#NoUsage]", None),
    ('the canary alone, from a clean build', CANARY_LINE, None, True),
    ('no canary in the log', "/w/Sources/ProxyKernel/A.swift:3:1: warning: immutable value 'x' was never used [#NoUsage]", 'HandlerIsolationCanary.swift: its capture warning is missing', True),
    ('its note line', "     |                 `- warning: capture of 'self' with non-Sendable type 'H' in a '@Sendable' closure [#SendableClosureCaptures]", None),
]

failures = 0
for name, source, unconverted, bindings, expected in source_cases:
    with tempfile.TemporaryDirectory() as directory:
        kernel = Path(directory) / check.KERNEL
        kernel.mkdir(parents=True)
        files = source if isinstance(source, dict) else ({} if source is None else {'F.swift': source})
        for file_name, text in files.items():
            (kernel / file_name).write_text(text)
        problems = check.check_sources(Path(directory), unconverted, bindings)
    ok = not problems if expected is None else len(problems) == 1 and expected in problems[0]
    if not ok:
        failures += 1
        print(f'FAIL: {name}: expected {expected!r}, got {problems}', file=sys.stderr)
for name, log, expected, *canary in log_cases:
    problems = check.check_build_log(log, require_canary=bool(canary))
    ok = not problems if expected is None else len(problems) == 1 and expected in problems[0]
    if not ok:
        failures += 1
        print(f'FAIL: {name}: expected {expected!r}, got {problems}', file=sys.stderr)

if failures:
    sys.exit(1)
print(f'PASS: {len(source_cases) + len(log_cases)} handler isolation fixtures')
