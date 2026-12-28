#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the actual pmctl against private listeners. A usage error must precede even a connect (#482)."""
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
from contextlib import ExitStack

binary = Path(sys.argv[1]).resolve()

with tempfile.TemporaryDirectory(dir='/tmp') as tmp, ExitStack() as stack:
    root = Path(tmp)
    listeners = {}
    for path in ('control.sock', 'other/control.sock', '--json', '--follow/control.sock'):
        (root / path).parent.mkdir(exist_ok=True)
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        listener.bind(str(root / path))
        listener.listen()
        listeners[listener] = path

    def run(*args, error=None, request=None):
        with subprocess.Popen([binary, *args], cwd=root, env=dict(os.environ, PM_CONFIG_DIR=tmp),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as process:
            try:
                ready, _, _ = select.select([process.stdout, *listeners], [], [], 5)
                received = None
                for listener in ready:
                    if listener in listeners:
                        connection, _ = listener.accept()
                        with connection:
                            connection.settimeout(5)
                            with connection.makefile('rb') as stream:
                                frame = json.loads(stream.readline())
                            received = (listeners[listener], frame['command'], frame['arguments'])
                            connection.sendall(b'{"protocolVersion":1,"success":true}\n')
                output, _ = process.communicate(timeout=5)
            finally:
                if process.poll() is None:
                    process.kill()
        assert received == request, (
            f'pmctl {args} sent {received}, expected {request}. Validate paths before choosing a socket or sending Stop (#482).')
        assert process.returncode == (2 if error else 0) and (not error or error in output), (
            f'pmctl {args} exited {process.returncode} with {output!r}. Report {error!r} as a usage error before I/O (#482).')
        return output

    for command, option in [('stop', '--socket'), ('stop', '--state-dir'), ('events', '--events-file'), ('diag', '--output')]:
        run(command, option, error=option)
        for value in ('', '  ', '--json', '--follow', '--help', '-path'):
            run(command, option, value, error=option)
    run('--state-dir', '--socket', 'control.sock', 'stop', error='--state-dir')
    run('stop', '--socket', 'control.sock', '--state-dir', error='--state-dir')
    run('stop', '--socket', 'control.sock', '--socket', error='--socket')
    run('stop', '--socket=other', error='--socket')
    assert not list(root.glob('proxymanager-diag-*')), 'Validate --output before creating the default diagnostic bundle (#482).'

    assert './-path' in run('--help'), 'Document how to pass a path starting with a dash (#482).'
    run('stop', request=('control.sock', 'stop', []))
    run('--state-dir', 'other', 'stop', request=('other/control.sock', 'stop', []))
    run('--socket', './--json', 'stop', '--state-dir', 'other', request=('--json', 'stop', []))
    run('set-profile', 'Work', '--socket', 'control.sock', 'VPN', request=('control.sock', 'set-profile', ['Work VPN']))
    (root / 'custom').write_text('{"event":"fixture"}\n')
    assert run('--events-file', 'custom', 'events', '--json') == (root / 'custom').read_text(), (
        'Read the explicit event file even when the path precedes the command (#482).')
