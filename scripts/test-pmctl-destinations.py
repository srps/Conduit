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

    def run(*args, error=None, contacts=None):
        # The listener reads one request and leaves, so a command that reaches it fails with 1. A usage error is 2.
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
                                json.loads(stream.readline())
                            received = listeners[listener]
                output, _ = process.communicate(timeout=5)
            finally:
                if process.poll() is None:
                    process.kill()
        assert received == contacts, (
            f'pmctl {args} contacted {received}, expected {contacts}. Validate paths before choosing a socket or sending Stop (#482).')
        assert process.returncode == (2 if error else 1 if contacts else 0) and (not error or error in output), (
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
    run('stop', contacts='control.sock')
    run('--state-dir', 'other', 'stop', contacts='other/control.sock')
    run('--socket', './--json', 'stop', '--state-dir', 'other', contacts='--json')
    run('test', 'Work', '--socket', 'control.sock', 'VPN', contacts='control.sock')
    (root / 'custom').write_text('{"event":"fixture"}\n')
    assert run('--events-file', 'custom', 'events', '--json') == (root / 'custom').read_text(), (
        'Read the explicit event file even when the path precedes the command (#482).')
