# 0078: One control protocol, and the daemon saves the NTLM hash

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #586)
- Implementation: partial
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Two protocols control Conduit today:

- `pmctl` and `pm-proxy` use the first one, from the initial release. It has one request and one reply per connection. Four of its eight commands answer `not_implemented`.
- The app uses the second one ([0014](0014-runtime-client-stream.md)), inside its own process. It adds request IDs, live updates, paged lists and a way to look up a lost reply.

0014 kept the first one unchanged so that its own change stayed small. Nothing found in the code needs both.

`ConduitDaemon` has no control socket yet, so it has to serve one of them ([0002](0002-daemon-first-ownership.md)). 0002 also left open who saves the NTLM password. The Keychain lets only the exact build that saved an entry read it without a prompt. An entry the app saves therefore raises a prompt when the daemon first reads it ([measured](../design-daemon-first-control-plane.md#credential-and-auth-model)).

The owner asked for one protocol for every program, and for the daemon to save the hash.

## Decision

### One protocol

1. The app, `ConduitDaemon`, `pmctl` and `pm-proxy` speak the protocol of 0014. The first protocol is deleted with its client and server once `pmctl` and `pm-proxy` have moved. This replaces only the sentence of 0014 that preserves the first protocol's commands, replies and 16 KiB bound.
2. The service behind it is its own module, `ConduitControl`. It does not depend on `PlatformMac`, so `pm-proxy` can serve the protocol and still cannot change the Mac's settings.
3. `pm-proxy` answers status, stop, reload and upstream tests, as it does today. It refuses the rest with a stable code. Stop ends the process there. In the daemon, Stop stops the runtime and the daemon stays up, so that Start can follow.
4. `pmctl status --json` prints the snapshot of this protocol. Its fields differ from today's.
5. A frame of another protocol version is refused with `unsupported_version`, before anything else in it is read.

### Who may connect

6. **Ordinary commands and status** accept any process of the same user. The socket file is `0600` and each connection's user is checked. A program running as the user could run `pmctl` anyway, so a stricter check would stop nothing.
7. **Settings and the NTLM hash** use a separate private connection. Each side checks the other's code signature from the connection's audit token, as the helper does ([0009](0009-helper-caller-identity.md)): the same certificate, the expected identifier and the hardened runtime. The daemon admits only the app.
8. **A build without a signing identity cannot be checked.** It accepts settings from the same user and refuses the hash. The app then goes on saving the hash itself, as today.

### The NTLM hash

9. The app turns the password into the NTLM hash and sends only the hash and the identity it belongs to. The password stays in the app.
10. The daemon saves the hash in the login Keychain and is the only program that reads it. The private connection can set it or clear it. No command returns it.
11. The hash is `SecretBytes` on both sides and never appears in an event, a log line or an error.

Kerberos uses none of this.

## Alternatives

- **The daemon serves both protocols.** Every later command would be written, bounded and tested twice.
- **Everything moves to the first protocol.** It has no live updates and no answer for a lost Stop.
- **`pm-proxy` composes `RuntimeHost`.** It would then link `PlatformMac`. Not linking it is what makes `pm-proxy` safe for agents and CI.
- **The app goes on saving the hash.** The user approves an access prompt when the daemon first reads it. Whether **Always Allow** lasts through later saves is not tested.
- **The Secure Enclave.** It holds keys, not passwords, so it could only encrypt the hash. A second ad-hoc signed program used the first one's Enclave key once it had the key's stored form (tested on 2026-12-30, macOS 27.3). It would protect a copied file, not the hash on this Mac, and NTLM needs the hash in ordinary memory.
- **The data protection Keychain.** Apple requires an entitlement authorized by a provisioning profile ([TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)), which Conduit does not have.

## Consequences

- A new command is defined, bounded and tested once.
- A script that reads `pmctl status --json` breaks once, and the release notes must say so.
- The hash crosses a local connection when the user saves it. The signature checks keep other programs from reading it there or from replacing it.
- An update of the daemon still raises one Keychain prompt.

Known limits:

- A program running as the user can still edit the settings file directly, as it can today.
- The hash is enough to sign in with NTLM, and the daemon holds it in memory while it runs, as the app does today.

## Invariants and verification

- `pm-proxy` does not link `PlatformMac`.
- One set of codec and service tests covers every client and server.
- A process of another user is refused. Another program of the same user can read status, and is refused on the private connection of a signed build.
- No request returns the hash, and no event, log or error contains it.

The socket needs unit tests and a `pm-sim` scenario. The private connection needs an owner check on a signed build.

The design is disproved if `pm-proxy` needs a machine effect to answer its commands, or if the daemon cannot read an entry it saved without a prompt.

## Implementation evidence

- [`ConduitControl`](../../Sources/ConduitControl/RuntimeServiceCore.swift) holds the service, its limits and its [in-memory transport](../../Sources/ConduitControl/RuntimeInMemoryTransport.swift), moved out of `ConduitRuntime` with no change in behaviour. [`Package.swift`](../../Package.swift) gives it no `PlatformMac` dependency.
- The private channel is its own transport, [`RuntimePrivateTransport`](../../Sources/ConduitRuntime/RuntimePrivateEditor.swift), so the service can run without one.
- [`RuntimeSocketServer`](../../Sources/ConduitControl/RuntimeSocketServer.swift) serves the protocol on a Unix socket, and [`ControlSocketTransport`](../../Sources/ConduitShared/ControlSocketTransport.swift) is its client. Both use one [connection type](../../Sources/ConduitShared/ControlSocketConnection.swift).
- [`RuntimeSocketFile`](../../Sources/ConduitControl/RuntimeSocketFile.swift) owns the path through a lock file, which also records the socket it made. The next start removes only that one, so it replaces a socket a crash left behind and leaves every other file alone (#483).
- [`ControlSocketTests`](../../Tests/ConduitTests/ControlSocketTests.swift) cover what a client may claim after each way a request can end. [`pm-sim control-socket`](../../Sources/pm-sim/ControlSocketScenarios.swift) runs the actual service, server and client together, and kills a second process that serves the socket: items 5 and 6 above, except that no process of another user is available to try.

- `pm-proxy` serves this protocol through [`HeadlessControlOwner`](../../Sources/ConduitControl/HeadlessControlOwner.swift), and [`pmctl`](../../Sources/pmctl/ControlSession.swift) is its client. The first protocol is deleted (items 1 to 5). `pmctl stop` stops everything and ends `pm-proxy` ([0080](0080-stop-and-start-everything.md)). [`pm-sim headless-control`](../../Sources/pm-sim/HeadlessControlScenario.swift) runs those requests against a real orchestrator, and [`test-security-boundaries.py`](../../scripts/test-security-boundaries.py) runs the two programs together.
- `ConduitDaemon` serves this protocol through [`RuntimeControlSocket`](../../Sources/ConduitRuntime/RuntimeControlSocket.swift). Its Stop and Start are [0080](0080-stop-and-start-everything.md).
- `pmctl set-profile` is removed. No runtime ever accepted it.

Remaining: the private connection with the hash.

Does not prove: that a process of another user is refused, or anything about the private connection or the Keychain.

## Open questions

- How a hash the app saved earlier moves to the daemon without a prompt. The app can read its own entry, so it could hand it over once. This is decided with the code for the private connection.
