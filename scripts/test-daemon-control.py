#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run ConduitDaemon and pmctl together: start, stop, crash, and both at once.

Build both products first, then run: python3 scripts/test-daemon-control.py [ConduitDaemon] [pmctl]
Each daemon has its own scratch state directory, every macOS setting off, no upstream, and ports the system chooses. The run
fails if the Mac's proxy or resolver settings differ afterwards.
"""
import concurrent.futures
import http.server
import json
import os
from pathlib import Path
import random
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

DAEMON = Path(sys.argv[1] if len(sys.argv) > 1 else '.build/debug/ConduitDaemon').resolve()
PMCTL = Path(sys.argv[2] if len(sys.argv) > 2 else DAEMON.with_name('pmctl')).resolve()
RULE = '''
Why: `pmctl stop` holds until the next start, also after a crash, and changes no setting. Stopping DNS by itself saves it as turned
off, so a stop sent module by module would leave DNS off after the next start, and a Mac whose system DNS Conduit manages would then
run without it. Everything else that the settings turn on must run, whatever happens to the daemon, its socket or one of its ports.
Fix: keep `pmctl stop` on `stopRuntime`, and what runs to the one loop in Sources/ConduitRuntime/RuntimeHostKeeper.swift.
See: docs/decisions/0080-stop-and-start-everything.md and docs/decisions/0081-the-daemon-keeps-running-what-should-run.md. If a rule
no longer fits, change its record and this script together.'''
failures = []
RUNNING, STOPPED = ('running', 'running'), ('stopped', 'stopped')


def report(name, passed, detail=''):
    print(f'  [{"PASS" if passed else "FAIL"}] {name}' + (f' ({detail})' if detail and not passed else ''), flush=True)
    if not passed:
        failures.append(name)


def until(check, seconds=15):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if value := check():
            return value
        time.sleep(0.05)
    return None


def machine():
    resolvers = Path('/etc/resolver')
    return (subprocess.run(['scutil', '--proxy'], capture_output=True, text=True).stdout,
            sorted(p.name for p in resolvers.iterdir()) if resolvers.is_dir() else None)


class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Length', '2')
        self.end_headers()
        self.wfile.write(b'ok')

    def log_message(self, *_):
        pass


class Daemon:
    """A daemon over one state directory. `run` starts a process on it, and may be called again after one ended."""

    def __init__(self, work, name, **config):
        self.state = work / name
        self.state.mkdir()
        (self.state / 'config.json').write_text(json.dumps({
            'localPort': 0, 'authMode': 'none', 'upstreams': [], 'strictMode': False,
            'dnsForwarderEnabled': True, 'dnsForwarderPort': 0, **config}))
        (self.state / 'platform.json').write_text(json.dumps(dict.fromkeys(
            ('manageSystemProxy', 'manageEnvironmentVariables', 'manageDNSResolvers', 'manageSystemDNS', 'launchAtLogin'), False)))
        self.process = None

    def launch(self, *arguments):
        with (self.state / 'daemon.log').open('a') as log:
            self.process = subprocess.Popen([DAEMON, '--state-dir', self.state, *arguments], stdout=log, stderr=log)

    def run(self, *arguments):
        self.launch(*arguments)
        return bool(until(lambda: self.pmctl('status').returncode == 0))

    def pmctl(self, *command):
        return subprocess.run([PMCTL, *command, '--state-dir', self.state], capture_output=True, text=True, timeout=60)

    def status(self):
        result = self.pmctl('status', '--json')
        return json.loads(result.stdout) if result.returncode == 0 else {}

    def states(self):
        now = self.status()
        return now.get('proxyState'), now.get('dnsRunState')

    def port(self, listener):
        return self.status().get('bindings', {}).get(listener, {}).get('port')

    def dns_answers(self, port=None):
        """Whether the forwarder replies at all: a refusal is a reply, and silence is not."""
        query = bytes.fromhex('005001000001000000000000') + b'\x09localhost\x00\x00\x01\x00\x01'
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(5)
            try:
                client.connect(('127.0.0.1', port or self.port('dns')))
                client.send(query)
                return client.recv(512)[:2] == query[:2]
            except OSError:
                return False

    def fetch(self, origin, port=None):
        """What a program behind the proxy gets."""
        port = port or self.port('proxy')
        return subprocess.run(['curl', '-s', '-m', '5', '--noproxy', '', '-x', f'http://127.0.0.1:{port}', origin],
                              capture_output=True, text=True).stdout

    def files(self):
        return [(self.state / name).read_bytes() for name in ('config.json', 'platform.json')]

    def events(self):
        file = self.state / 'events.ndjson'
        return file.read_text() if file.exists() else ''

    def end(self, number=signal.SIGTERM):
        self.process.send_signal(number)
        return self.process.wait(timeout=20)


def check_start_and_stop(work, origin):
    print('Start and stop')
    daemon = Daemon(work, 'a')
    report('the daemon answers before anything runs', daemon.run() and daemon.states() == STOPPED, daemon.states())
    settings = daemon.files()
    started = daemon.pmctl('start')
    report('start brings up the proxy and DNS', started.returncode == 0 and daemon.states() == RUNNING, started.stderr)
    report('traffic passes and DNS answers', daemon.fetch(origin) == 'ok' and daemon.dns_answers())
    port, dns = daemon.port('proxy'), daemon.port('dns')
    stopped = daemon.pmctl('stop')
    report('stop takes both down and the daemon stays', stopped.returncode == 0 and daemon.states() == STOPPED, stopped.stderr)
    report('both ports are closed', daemon.fetch(origin, port) == '' and not daemon.dns_answers(dns))
    report('no setting changed', daemon.files() == settings)
    report('start brings DNS back', daemon.pmctl('start').returncode == 0 and daemon.states() == RUNNING, daemon.states())
    report('traffic passes and DNS answers again', daemon.fetch(origin) == 'ok' and daemon.dns_answers())
    report('reload works while it runs', daemon.pmctl('reload').returncode == 0)
    refused = subprocess.run([DAEMON, '--state-dir', daemon.state], capture_output=True, text=True, timeout=20)
    report('a second daemon on the same settings is refused', refused.returncode != 0)
    report('and the first one still answers', daemon.states() == RUNNING)

    daemon.pmctl('stop')
    config = json.loads((daemon.state / 'config.json').read_text())
    # A start that is admitted and not launched yet shows as stopped too, so a stop that is not sent would let it go ahead.
    revision = daemon.status()['stamp']['lifecycleRevision']
    again = daemon.pmctl('stop')
    report('stop reaches a daemon that shows everything as stopped',
           again.returncode == 0 and daemon.status()['stamp']['lifecycleRevision'] > revision, again.stderr)
    (daemon.state / 'config.json').write_text(json.dumps({**config, 'profileName': 'Edited'}))
    reloaded = daemon.pmctl('reload')
    report('reload works while it is stopped, and starts nothing',
           reloaded.returncode == 0 and daemon.states() == STOPPED, reloaded.stderr)
    daemon.pmctl('start')
    report('the next start uses the edited settings', daemon.status().get('profileName') == 'Edited', daemon.status().get('profileName'))
    daemon.pmctl('stop')
    report('SIGTERM ends it cleanly', daemon.end() == 0)
    report('its socket is gone', not (daemon.state / 'control.sock').exists())
    report('and pmctl says so', 'Nothing answers' in daemon.pmctl('status').stderr)


def check_what_outlasts_a_restart(work, origin):
    """What a command reported as done must hold for the next daemon, however this one ended."""
    print('A stop and a start outlast the daemon')
    daemon = Daemon(work, 'i')
    daemon.run('--start-runtime')
    report('a new daemon runs what the settings turn on', bool(until(lambda: daemon.states() == RUNNING)), daemon.states())
    settings, wrong = daemon.files(), []
    for number in (signal.SIGKILL, signal.SIGTERM):
        for command, expected in (('stop', STOPPED), ('start', RUNNING)):
            answer = daemon.pmctl(command)
            daemon.end(number)
            daemon.run('--start-runtime')
            held = until(lambda: daemon.states() == expected)
            # A wrong start would come after the first look.
            time.sleep(0.3)
            if answer.returncode or not held or daemon.states() != expected:
                wrong.append(f'{command}, {number.name}: {daemon.states()} {answer.stderr.strip()}')
    report('the next daemon keeps to both, after a crash and after an ordinary end', not wrong, ' | '.join(wrong))
    report('no setting changed', daemon.files() == settings)

    record = daemon.state / 'stopped.json'
    record.unlink()
    record.mkdir()
    answer = daemon.pmctl('stop')
    report('a stop that cannot be recorded works and says that it will not last',
           answer.returncode == 0 and 'starts again' in answer.stdout and daemon.states() == STOPPED, answer.stdout + answer.stderr)
    record.rmdir()
    daemon.end(signal.SIGKILL)
    record.write_text('{')
    daemon.run('--start-runtime')
    report('a record that cannot be read stops nothing', bool(until(lambda: daemon.states() == RUNNING)), daemon.states())
    report('and an event says so', bool(until(lambda: 'keeper.stops_unreadable' in daemon.events())))
    daemon.end()


def check_crash(work, origin):
    print('Crash')
    daemon = Daemon(work, 'b')
    daemon.run('--start-runtime')
    until(lambda: daemon.states() == RUNNING)
    for _ in range(3):
        daemon.end(signal.SIGKILL)
        left = (daemon.state / 'control.sock').exists()
        answered = daemon.run('--start-runtime') and until(lambda: daemon.states() == RUNNING)
        if not (left and answered and daemon.fetch(origin) == 'ok'):
            report('a new daemon takes over a killed one\'s socket', False, f'left={left} answered={answered}')
            break
    else:
        report('a new daemon takes over a killed one\'s socket, three times', True)

    # Killed at a random moment of a stop or a start: pmctl must end, and the next daemon must work.
    random.seed(80)
    ended, unclear = True, []
    for number in range(8):
        command = subprocess.Popen([PMCTL, ('stop', 'start')[number % 2], '--state-dir', daemon.state],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(random.uniform(0, 0.06))
        daemon.end(signal.SIGKILL)
        try:
            command.wait(timeout=15)
        except subprocess.TimeoutExpired:
            command.kill()
            ended = False
        daemon.run('--start-runtime')
        # Each command found the other's result, so a cut-off one leaves each part as it was or as it should become. Then all agree again.
        target = (STOPPED, RUNNING)[number % 2]
        if not until(lambda: set(daemon.states()) <= {'running', 'stopped'}):
            unclear.append(daemon.states())
        daemon.pmctl(('stop', 'start')[number % 2])
        if not until(lambda: daemon.states() == target):
            unclear.append(daemon.states())
    report('pmctl never hangs when the daemon dies under it', ended)
    report('the next daemon comes back to a clear state each time', not unclear, unclear)
    report('DNS is still saved as on', json.loads((daemon.state / 'config.json').read_text())['dnsForwarderEnabled'])
    report('and start works', daemon.pmctl('start').returncode == 0 and daemon.states() == RUNNING, daemon.states())
    daemon.end()


def cut_after_stop(daemon, path, clean):
    """A socket in front of the daemon's own that dies as soon as a Stop went through, as the daemon does when it is killed then.
    A host that ends in order removes its socket file; a killed one leaves it."""
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(path))
    listener.listen()
    dead = threading.Event()

    def pump(source, target, watch):
        try:
            while data := source.recv(65536):
                target.sendall(data)
                if watch and b'stop-runtime' in data:
                    if clean:
                        path.unlink()
                    dead.set()
                    listener.close()
                    break
        except OSError:
            pass
        for end in (source, target):
            try:
                end.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def accept():
        while not dead.is_set():
            try:
                client, _ = listener.accept()
            except OSError:
                return
            server = socket.socket(socket.AF_UNIX)
            server.connect(str(daemon.state / 'control.sock'))
            threading.Thread(target=pump, args=(client, server, True), daemon=True).start()
            threading.Thread(target=pump, args=(server, client, False), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()


def check_death_during_stop(work, origin):
    print('A daemon that dies while it stops')
    daemon = Daemon(work, 'e')
    daemon.run('--start-runtime')
    for clean, expected in ((False, 'pmctl does not call a killed daemon stopped'), (True, 'pmctl reports a host that ended in order as stopped')):
        until(lambda: daemon.states() == RUNNING)
        path = daemon.state / f'cut-{clean}.sock'
        cut_after_stop(daemon, path, clean)
        answer = daemon.pmctl('stop', '--socket', path)
        report(expected, (answer.returncode == 0) == clean, f'rc={answer.returncode} {answer.stdout.strip()} {answer.stderr.strip()}')
        until(lambda: daemon.states() == STOPPED)
        daemon.pmctl('start')
    daemon.end()


def check_stop_during_launch(work, origin):
    """The daemon's own start runs behind its open socket, so a stop can come before it is done. launchd starts a daemon that exits
    again, with everything on, so it must stay up and stay stopped."""
    print('A stop while the daemon starts')
    daemon = Daemon(work, 'g')
    exited, undone, refused, unstarted = [], [], [], []
    for attempt in range(12):
        daemon.launch('--start-runtime')
        until(lambda: (daemon.state / 'control.sock').exists())
        time.sleep(attempt * 0.004)
        answer = daemon.pmctl('stop')
        if answer.returncode:
            refused.append(answer.stderr.strip())
        time.sleep(0.3)
        if daemon.process.poll() is not None:
            exited.append(daemon.process.returncode)
        elif daemon.states() != STOPPED:
            undone.append(daemon.states())
        # The next launch must have something to start.
        elif daemon.pmctl('start').returncode or daemon.states() != RUNNING:
            unstarted.append(daemon.states())
        daemon.end()
    report('pmctl stop succeeds', not refused, ' | '.join(refused[:2]))
    report('the daemon stays up', not exited, f'exited {len(exited)} of 12 times')
    report('and stays stopped', not undone, undone[:2])
    report('until the next start', not unstarted, unstarted[:2])
    # launchd ends a daemon with SIGTERM, also one that has only begun.
    ends = []
    for attempt in range(8):
        daemon.launch('--start-runtime')
        until(lambda: (daemon.state / 'control.sock').exists())
        time.sleep(attempt * 0.003)
        ends.append((daemon.end(), (daemon.state / 'control.sock').exists()))
    report('SIGTERM during the start ends it cleanly', all(end == (0, False) for end in ends), ends)


def check_taken_port(work, origin):
    """One part that cannot start must take nothing else down, and the daemon stays up so that pmctl can say why."""
    print('Another program on the proxy\'s port')
    with socket.create_server(('127.0.0.1', 0)) as holder:
        daemon = Daemon(work, 'h', localPort=holder.getsockname()[1])
        daemon.launch('--start-runtime')
        report('DNS runs all the same', bool(until(lambda: daemon.states()[1] == 'running')) and daemon.dns_answers(), daemon.states())
        failed = until(lambda: 'keeper.retry_scheduled' in daemon.events(), 30)
        shown = daemon.pmctl('status').stdout
        report('the daemon stays up and pmctl names the reason', bool(failed) and 'proxy error' in shown, shown)
        config = json.loads((daemon.state / 'config.json').read_text())
        (daemon.state / 'config.json').write_text(json.dumps({**config, 'localPort': 0}))
        daemon.pmctl('reload')
        report('a reload with another port starts the proxy at once',
               bool(until(lambda: daemon.states() == RUNNING, 10)) and daemon.fetch(origin) == 'ok', daemon.states())
        report('SIGTERM ends it cleanly', daemon.end() == 0)


def check_blocked_socket(work, origin):
    print('Something else in the socket\'s place')
    daemon = Daemon(work, 'c')
    place = daemon.state / 'control.sock'
    place.write_text('mine')
    daemon.launch('--start-runtime')
    ready = until(lambda: (daemon.state / 'snapshot.json').exists() and '"daemon.ready"' in daemon.events())
    port = json.loads((daemon.state / 'daemon-ready.json').read_text())['bindings']['proxyPort'] if ready else None
    report('the daemon serves all the same', bool(ready) and daemon.fetch(origin, port) == 'ok', f'port={port}')
    report('it says why pmctl cannot reach it', 'reason=occupied' in daemon.events())
    report('it leaves the file alone', place.read_text() == 'mine')
    report('SIGTERM still ends it cleanly', daemon.end() == 0)


def check_full_queue(work, origin):
    """macOS refuses a connection to a full queue with the error of a dead socket, so pmctl must not take the first refusal as the end."""
    print('More clients than the daemon has let in')
    daemon = Daemon(work, 'f')
    daemon.run()
    path, waiting = str(daemon.state / 'control.sock'), []
    daemon.process.send_signal(signal.SIGSTOP)
    try:
        while len(waiting) < 1000:
            client = socket.socket(socket.AF_UNIX)
            waiting.append(client)
            client.settimeout(1)
            client.connect(path)
    except OSError:
        pass
    asked = subprocess.Popen([PMCTL, 'status', '--state-dir', daemon.state], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    time.sleep(0.3)
    daemon.process.send_signal(signal.SIGCONT)
    for client in waiting:
        client.close()
    error = asked.communicate(timeout=30)[1]
    report('pmctl waits for a place', asked.returncode == 0, f'{len(waiting) - 1} were waiting: {error.strip()}')
    daemon.end()


def check_many_at_once(work, origin):
    print('Many commands at once')
    daemon = Daemon(work, 'd')
    daemon.run()
    settings = daemon.files()
    commands = [('start',), ('stop',), ('status', '--json'), ('reload',)] * 8
    random.shuffle(commands)
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(commands)) as pool:
        results = list(pool.map(lambda command: (command[0], daemon.pmctl(*command)), commands))
    unclear = [f'{name}: {r.stderr.strip()}' for name, r in results
               if r.returncode and not any(reason in r.stderr for reason in ('came first', 'superseded', 'took its place', 'stale_revision'))]
    report('each one succeeds or names the command that came first', not unclear, ' | '.join(unclear[:3])[:600])
    report('every status answers', all(r.returncode == 0 for name, r in results if name == 'status'))
    report('a last stop wins', daemon.pmctl('stop').returncode == 0 and daemon.states() == STOPPED, daemon.states())
    report('no setting changed', daemon.files() == settings)
    report('a last start works', daemon.pmctl('start').returncode == 0 and daemon.fetch(origin) == 'ok')
    # The daemon dies while clients are connected: none of them may keep it from ending.
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        waiting = [pool.submit(daemon.pmctl, 'stop') for _ in range(4)]
        report('SIGTERM during a stop ends it cleanly', daemon.end() == 0)
        for future in waiting:
            future.result()


def main():
    for binary in (DAEMON, PMCTL):
        if not binary.exists():
            raise SystemExit(f'{binary} is missing: run `xcrun swift build --product {binary.name}` first.')
    before = machine()
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Origin)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    origin = f'http://127.0.0.1:{server.server_port}/'
    # A short path: each state directory holds a socket.
    work = Path(tempfile.mkdtemp(prefix='pm-dc-', dir='/tmp'))
    running = []
    original = Daemon.__init__

    def tracked(self, *arguments, **options):
        original(self, *arguments, **options)
        running.append(self)

    Daemon.__init__ = tracked
    try:
        for check in (check_start_and_stop, check_what_outlasts_a_restart, check_crash, check_death_during_stop, check_stop_during_launch, check_taken_port, check_blocked_socket, check_full_queue, check_many_at_once):
            check(work, origin)
    finally:
        for daemon in running:
            if daemon.process and daemon.process.poll() is None:
                daemon.process.kill()
                daemon.process.wait()
        if failures:
            for daemon in running:
                print(f'--- {daemon.state.name}\n' + (daemon.state / 'daemon.log').read_text()[-1500:])
        shutil.rmtree(work)
    report('the Mac\'s proxy and resolver settings are as before', machine() == before)
    if failures:
        print(f'FAIL: {len(failures)} of the checks above.{RULE}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    os.environ['NO_PROXY'] = ''
    raise SystemExit(main())
