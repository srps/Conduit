#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check that ConduitDaemon signs in to a proxy from launchd, against a made-up corporate network in Docker.

    xcrun swift build --product ConduitDaemon && xcrun swift build --product pmctl
    scripts/signin-lab/lab.py            # build the network, run every check, remove everything
    scripts/signin-lab/lab.py --keep     # leave the network up afterwards, for work by hand
    scripts/signin-lab/lab.py --down     # remove a network left up

It needs Docker and a logged-in desktop session. For the length of the run it adds to your login session: a launchd job
(io.github.srps.Conduit.signin-lab), a Kerberos ticket for labuser@CONDUIT.TEST and short-lived login Keychain entries.
All are removed at the end, also after a failure. The daemon runs with its own state directory and with every macOS
setting off, and the run fails if the proxy, resolver or shell settings differ afterwards. It stops at once if you hold
a Kerberos ticket already, because a second one would change which ticket your programs use.
"""
import argparse
import hashlib
import http.server
import json
import os
import plistlib
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
NAME = 'conduit-signin-lab'
LABEL = 'io.github.srps.Conduit.signin-lab'
DOMAIN = f'gui/{os.getuid()}'
PRINCIPAL = 'labuser@CONDUIT.TEST'
PROXY_PORT, KDC_PORT, DAEMON_PORT = 13128, 18088, 13180
CLOSED_PORT = 13129  # Nothing listens here.
# Two names for one page. Only a daemon that follows the PAC reaches the first and not the second: without it, both go to the lab's proxy.
PAC = f'''function FindProxyForURL(url, host) {{
  return host == "origin.conduit.test" ? "PROXY proxy.localhost:{PROXY_PORT}" : "PROXY proxy.localhost:{CLOSED_PORT}";
}}
'''
KRB5 = {**os.environ, 'KRB5_CONFIG': str(HERE / 'krb5.conf')}
failures = []


def run(*command, **options):
    return subprocess.run([str(part) for part in command], capture_output=True, text=True, **options)


def must(*command, **options):
    result = run(*command, **options)
    if result.returncode:
        raise SystemExit(f'{Path(str(command[0])).name} {command[1]} failed: {(result.stderr or result.stdout).strip()}')
    return result.stdout.strip()


def report(name, passed, detail=''):
    print(f'  [{"PASS" if passed else "FAIL"}] {name}' + (f' ({detail})' if detail else ''), flush=True)
    if not passed:
        failures.append(name)


def until(seconds, check):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if value := check():
            return value
        time.sleep(0.25)
    return None


def fetch(port, host='origin.conduit.test'):
    """The HTTP status of the page that only the lab's proxy can reach, asked for through a CONNECT tunnel."""
    result = run('curl', '-s', '-p', '-x', f'http://127.0.0.1:{port}', '-m', '10', '-o', '/dev/null',
                 '-w', '%{http_connect} %{http_code}', f'http://{host}:8000/')
    return result.stdout


def machine():
    """What a run must leave as it found it."""
    home = Path.home()
    files = [home / name for name in ('.zshrc', '.zprofile', '.zshenv', '.bashrc', '.bash_profile', '.profile')]
    resolvers = Path('/etc/resolver')
    return {
        'system proxy': run('scutil', '--proxy').stdout,
        'resolver files': sorted(p.name for p in resolvers.iterdir()) if resolvers.is_dir() else None,
        'shell files': [hashlib.sha256(f.read_bytes()).hexdigest() if f.is_file() else None for f in files],
        'session variables': [run('launchctl', 'getenv', name).stdout for name in ('HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy')],
    }


class Job:
    """ConduitDaemon as a launchd job in the login session, started again by launchd when it crashes."""

    def __init__(self, work, name, daemon, **config):
        self.state = work / name
        self.state.mkdir()
        # Both ports the PAC names: the daemon sends no sign-in to a proxy that is not one of its upstreams.
        upstreams = [{'id': f'6B0F1B1E-0000-4000-8000-00000000000{n}', 'name': f'lab{n}', 'host': 'proxy.localhost',
                      'port': port, 'enabled': True, 'priority': n} for n, port in enumerate((PROXY_PORT, CLOSED_PORT))]
        (self.state / 'config.json').write_text(json.dumps({
            'localPort': DAEMON_PORT, 'authMode': 'systemNegotiated', 'strictMode': True, 'upstreams': upstreams, **config}))
        (self.state / 'platform.json').write_text(json.dumps(dict.fromkeys(
            ('manageSystemProxy', 'manageEnvironmentVariables', 'manageDNSResolvers', 'manageSystemDNS', 'launchAtLogin'), False)))
        self.plist = work / f'{name}.plist'
        self.plist.write_bytes(plistlib.dumps({
            'Label': LABEL,
            'ProgramArguments': [str(daemon), '--state-dir', str(self.state), '--start-runtime'],
            'EnvironmentVariables': {'KRB5_CONFIG': KRB5['KRB5_CONFIG']},
            'RunAtLoad': True, 'KeepAlive': {'SuccessfulExit': False},
            'StandardErrorPath': str(self.state / 'stderr.log'), 'StandardOutPath': str(self.state / 'stdout.log')}))

    def __enter__(self):
        must('launchctl', 'bootstrap', DOMAIN, self.plist)
        if not until(15, self.listening):
            print((self.state / 'stderr.log').read_text()[-1500:])
            report(f'{self.state.name}: the daemon listens', False, 'its log is above')
        return self

    def __exit__(self, *_):
        remove_job()

    def listening(self):
        return run('nc', '-z', '127.0.0.1', DAEMON_PORT).returncode == 0

    def pid(self):
        for line in run('launchctl', 'print', f'{DOMAIN}/{LABEL}').stdout.splitlines():
            if line.strip().startswith('pid = '):
                return int(line.split('=')[1])
        return None

    def events(self):
        file = self.state / 'events.ndjson'
        return file.read_text() if file.exists() else ''


def remove_job():
    run('launchctl', 'bootout', f'{DOMAIN}/{LABEL}')
    until(10, lambda: run('launchctl', 'print', f'{DOMAIN}/{LABEL}').returncode != 0)


def remove_ticket():
    run('kdestroy', '-p', PRINCIPAL, env=KRB5)


def network_down():
    run('docker', 'rm', '-f', NAME)


def network_up():
    passwords = {'LAB_ADMIN': f'Aa1-{secrets.token_hex(10)}', 'LAB_USER': f'Aa1-{secrets.token_hex(10)}'}
    must('docker', 'build', '-q', '-t', NAME, HERE)
    network_down()
    # A `-e` with only a name takes the value from the environment, so no password is on a command line or in a file.
    # SYS_ADMIN: samba stores Windows file permissions in security.* attributes.
    must('docker', 'run', '-d', '--name', NAME, '--hostname', 'dc1', '--cap-add', 'SYS_ADMIN', '-e', 'LAB_ADMIN', '-e', 'LAB_USER',
         '--add-host', 'origin.conduit.test:127.0.0.1', '--add-host', 'elsewhere.conduit.test:127.0.0.1',
         '-p', f'127.0.0.1:{PROXY_PORT}:3128', '-p', f'127.0.0.1:{KDC_PORT}:88/tcp', NAME, env={**os.environ, **passwords})
    if not until(60, lambda: fetch(PROXY_PORT).startswith('407')):
        raise SystemExit(f'the network did not come up:\n{run("docker", "logs", "--tail", "30", NAME).stderr}')
    return passwords['LAB_USER']


def take_ticket(password):
    must('kinit', '--password-file=STDIN', PRINCIPAL, env=KRB5, input=password)


def serve_pac():
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header('Content-Type', 'application/x-ns-proxy-autoconfig')
            self.end_headers()
            self.wfile.write(PAC.encode())

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return f'http://127.0.0.1:{server.server_port}/lab.pac'


def check_kerberos(work, daemon, password):
    print('Kerberos from a launchd job')
    with Job(work, 'krb', daemon) as job:
        before = fetch(DAEMON_PORT)
        report('without a ticket the request is refused', before != '200 200', before)
        take_ticket(password)
        after = until(30, lambda: fetch(DAEMON_PORT) == '200 200')
        report('a ticket taken after the daemon started signs it in', bool(after))
        report('it signed in with Kerberos', 'auth.kerberos_succeeded' in job.events())
        first = job.pid()
        os.kill(first, signal.SIGKILL)
        second = until(30, lambda: (pid := job.pid()) and pid != first and job.listening() and pid)
        report('launchd starts it again after a crash', bool(second))
        report('it signs in again after the crash', bool(until(15, lambda: fetch(DAEMON_PORT) == '200 200')))


def check_control(work, daemon, pmctl):
    """pmctl against a daemon that launchd owns: a Stop must not make launchd start it again, and a crash must not cost its control."""
    print('pmctl and a launchd job')
    with Job(work, 'ctl', daemon) as job:
        def ask(command):
            return run(pmctl, command, '--state-dir', job.state)

        config = job.state / 'config.json'
        until(15, lambda: ask('status').returncode == 0)
        saved, pid = config.read_bytes(), job.pid()
        for when in ('', ' after a crash'):
            stopped = ask('stop')
            report(f'pmctl stop closes the proxy{when}', stopped.returncode == 0 and not job.listening(), stopped.stderr.strip())
            # Longer than launchd waits before it starts a job again.
            again = until(12, lambda: job.pid() != pid or job.listening())
            report(f'the daemon goes on, still stopped{when}', not again and ask('status').returncode == 0)
            started = ask('start')
            report(f'pmctl start signs in again{when}', started.returncode == 0 and fetch(DAEMON_PORT) == '200 200', started.stderr.strip())
            if when:
                break
            os.kill(pid, signal.SIGKILL)
            pid = until(30, lambda: (now := job.pid()) and now != pid and ask('status').returncode == 0 and job.listening() and now)
            report('launchd starts it again after a crash, and pmctl reaches it', bool(pid))
        report('no saved setting changed', config.read_bytes() == saved)


def check_pac(work, daemon):
    print('PAC from a launchd job')
    file = work / 'lab.pac'
    file.write_text(PAC)
    for name, url in (('file', f'file://{file}'), ('http', serve_pac())):
        with Job(work, f'pac-{name}', daemon, pacRoutingEnabled=True, pacURL=url) as job:
            until(10, lambda: '"pac.' in job.events())
            signed_in = until(10, lambda: fetch(DAEMON_PORT) == '200 200')
            worked = signed_in and fetch(DAEMON_PORT, 'elsewhere.conduit.test') != '200 200'
            failed = [json.loads(line).get('detail', '') for line in job.events().splitlines() if '"pac.' in line and 'fail' in line]
            report(f'a PAC file at a {name}: address chooses the proxy', bool(worked), '' if worked else ' '.join(failed[:1])[:300])


def check_keychain(work):
    print('Who can read a saved password without asking you')
    service, app, daemon = LABEL, work / 'app', work / 'daemon'
    must('xcrun', 'swiftc', '-suppress-warnings', '-o', app, HERE / 'keychain-entry.swift')
    shutil.copy(app, daemon)
    for binary, identifier in ((app, 'io.github.srps.Conduit'), (daemon, 'io.github.srps.Conduit.Daemon')):
        must('codesign', '-f', '-s', '-', '--identifier', identifier, binary)
    for writer, reader, expected in ((app, app, 'ok'), (app, daemon, 'needs-approval'), (daemon, daemon, 'ok')):
        account = f'{writer.name}-{reader.name}'
        must(writer, 'add', service, account, input='not a password')
        try:
            answer = run(reader, 'read', service, account).stdout.strip()
        finally:
            must(writer, 'delete', service, account)
        report(f'saved by the {writer.name}, read by the {reader.name}: {expected}', answer == expected, answer)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--keep', action='store_true')
    parser.add_argument('--down', action='store_true')
    parser.add_argument('--daemon', type=Path, default=ROOT / '.build/debug/ConduitDaemon')
    parser.add_argument('--pmctl', type=Path, default=ROOT / '.build/debug/pmctl')
    options = parser.parse_args()
    if options.down:
        network_down()
        return 0
    for binary in (options.daemon, options.pmctl):
        if not binary.exists():
            raise SystemExit(f'{binary} is missing: run `xcrun swift build --product {binary.name}` first.')
    if 'krbtgt/' in run('klist', '-A').stdout:
        raise SystemExit('You hold a Kerberos ticket. This check would change which ticket your programs use, so it stops here.')
    before = machine()
    # A short path: the state directory holds a socket.
    work = Path(tempfile.mkdtemp(prefix='conduit-lab-', dir='/tmp'))
    try:
        check_keychain(work)
        password = network_up()
        check_kerberos(work, options.daemon, password)
        check_control(work, options.daemon, options.pmctl)
        check_pac(work, options.daemon)
    finally:
        remove_job()
        remove_ticket()
        if not options.keep:
            network_down()
        shutil.rmtree(work)
    after = machine()
    changed = [name for name in before if before[name] != after[name]]
    report('this Mac is as it was', not changed, ', '.join(changed))
    print(f'{len(failures)} failed' if failures else 'all passed')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
