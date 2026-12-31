#!/usr/bin/env python3
"""Reject malformed recovery and handshake requests before composing either runtime host."""
import pathlib
import socket
import subprocess
import sys
import tempfile

with tempfile.TemporaryDirectory(prefix="conduit-worker-") as scratch:
    for binary in sys.argv[1:]:
        state = pathlib.Path(scratch) / pathlib.Path(binary).name
        for arguments in [
            ["--conduit-kerberos-ticket"],
            ["--conduit-kerberos-ticket", "bad host"],
            ["--conduit-kerberos-ticket", "--help"],
            ["--conduit-kerberos-ticket", "proxy.example", "--dev", "--dev-state-dir", str(state)],
            ["--conduit-kerberos-ticket", "proxy.example", "--state-dir", str(state)],
            ["--conduit-kerberos-handshakes", "proxy.example"],
            ["--conduit-kerberos-handshakes", "--dev", "--dev-state-dir", str(state)],
            ["--conduit-kerberos-handshakes", "--state-dir", str(state)],
        ]:
            result = subprocess.run([binary, *arguments], capture_output=True, timeout=5)
            assert result.returncode == 64, (binary, result.returncode, result.stderr)
            assert not result.stdout, (binary, "Unexpected worker output, bytes", len(result.stdout))
            assert not state.exists(), (binary, state)
        result = subprocess.run([binary, "--conduit-kerberos-handshakes"], stdin=subprocess.DEVNULL,
                                capture_output=True, timeout=5)
        assert result.returncode == 77 and not result.stdout, (
            f"{binary}: handshake worker must require the signed parent's sockets before reaching GSS "
            f"(FB26136647). Check peer admission. Exit {result.returncode}, stdout bytes {len(result.stdout)}"
        )
        # A local caller can supply exactly the right descriptors. It must
        # still fail peer validation before the worker sends its ready frame.
        initial, child_input = socket.socketpair()
        final, child_output = socket.socketpair()
        with initial, final:
            initial.settimeout(2)
            final.settimeout(2)
            with child_input, child_output:
                result = subprocess.run([binary, "--conduit-kerberos-handshakes"], stdin=child_input,
                                        stdout=child_output, stderr=subprocess.PIPE, timeout=5)
            assert result.returncode == 77 and not initial.recv(1) and not final.recv(1), (
                f"{binary}: reject a different executable on real socket pairs before answering "
                f"(FB26136647). Check both peer identities. Exit {result.returncode}"
            )
        if pathlib.Path(binary).name == "Conduit":
            result = subprocess.run([binary, "--conduit-update-helper-preflight", "--dev", "--dev-state-dir", str(state)],
                                    capture_output=True, timeout=5)
            assert result.returncode == 64, (binary, result.returncode, result.stderr)
            assert not state.exists(), (binary, state)
print("Kerberos worker entry points reject malformed requests without runtime startup")
