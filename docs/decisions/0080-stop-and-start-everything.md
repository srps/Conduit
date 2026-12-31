# 0080: `pmctl stop` stops everything for now, and `start` brings it back

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #589)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

`ConduitDaemon` now serves the control protocol ([0078](0078-one-control-protocol.md)), and `pmctl` is its first client. The protocol's Stop named one module: the proxy, DNS or the tunnels. `pmctl stop` therefore sent one Stop for each module that ran.

A Stop of DNS also saves DNS as off, so that a restart does not turn back on what the user turned off ([0015](0015-save-before-apply.md)). That suits the app's DNS switch. For `pmctl stop` it was wrong. The settings file said DNS was off, and the next start brought back only the proxy. This was reproduced with the `pmctl` of #588 against a daemon.

Three separate Stops also have no common result. A client that lost its connection between them left the runtime half stopped.

## Decision

1. The protocol has one Stop and one Start for the whole runtime, beside those of one module.
2. The Stop stops the proxy, DNS and the tunnels, and restores the Mac's settings. It changes no saved setting.
3. The Start starts what the saved settings turn on. It names the lifecycle revision its client read, and is refused when a Stop or Start came after that ([0035](0035-whole-request-lifecycle-validation.md)).
4. `pmctl stop` and `pmctl start` send these. A Stop of the DNS module still saves DNS as off.
5. The daemon keeps running after a Stop, so a Start can follow. `pm-proxy` ends with its Stop, as before, and has no Start. It no longer accepts the Stop of one module.
6. The whole Stop has a place of its own in the service. A host with no free place for other commands still takes it.
7. No client can end the daemon through its socket. A Quit is refused there. macOS ends the daemon.
8. The daemon serves traffic even when its socket cannot open. It reports each cause once and tries again until the socket opens.

9. A daemon that starts the runtime when it launches admits that Start before its socket opens. Every command of a client is therefore newer and wins. A Stop during the launch leaves the daemon running and stopped.

Item 9 and the first consequence below are replaced by [0081](0081-the-daemon-keeps-running-what-should-run.md): the daemon sends itself no Start, and a Stop lasts until someone starts Conduit again.

## Alternatives

- **`pmctl stop` turns everything off for good.** A stop for five minutes would then cost the user their DNS setting.
- **`pmctl` sends three Stops with a flag that saves nothing.** Every client would have to repeat the order and combine three results, and could be cut off between them.
- **`pmctl stop` ends the daemon.** Nothing would then be left to answer `pmctl start`. Under launchd the daemon could also be started again at once.
- **The daemon exits when its socket cannot open.** That ends the user's connections for the sake of a control channel.

## Consequences

- A Stop from `pmctl` lasts until the next Start or until the daemon starts again. A daemon that launchd starts after a crash or a login starts everything the settings turn on, also after a `pmctl stop`.
- `pmctl reload` on a stopped daemon reads the settings and says that they apply at the next start.
- The new place for the Stop raises the service's memory bound by about 156 KB, from 17,082,600 to 17,239,092 bytes.

## Invariants and verification

- A whole Stop leaves `config.json` and `platform.json` as they were, byte for byte.
- A Start whose client has not seen the latest Stop starts nothing.
- A Stop that cannot restore the system DNS fails, and DNS keeps answering. The next Stop finishes it.
- The Mac's DNS and proxy settings are its own after a Stop.
- `pmctl` does not report a daemon that was killed during a Stop as stopped.

The design is disproved if a client can need the whole Stop and be refused it for lack of room, or if a Stop leaves a changed settings file.

## Implementation evidence

- The commands are in [`ControlRuntimeCommands`](../../Sources/ConduitShared/ControlRuntimeCommands.swift). [`RuntimeHostControlOwner`](../../Sources/ConduitRuntime/RuntimeHostControlOwner.swift) maps them to the host's own whole Stop and Start (items 1 to 4 and 7).
- [`HeadlessControlOwner`](../../Sources/ConduitControl/HeadlessControlOwner.swift) serves the Stop in `pm-proxy` (item 5).
- [`RuntimeAliasTable`](../../Sources/ConduitControl/RuntimeAliasTable.swift) gives the Stop its place, and [`RuntimeServiceAdmissionTests`](../../Tests/ConduitTests/RuntimeServiceAdmissionTests.swift) fill every other one first (item 6).
- [`RuntimeControlSocket`](../../Sources/ConduitRuntime/RuntimeControlSocket.swift) opens the daemon's socket (item 8).
- [`pm-sim daemon-control`](../../Sources/pm-sim/DaemonControlScenario.swift) runs a host that manages the system DNS and proxy of a fake Mac, controlled through its actual socket. It covers each invariant above but the last.
- [`test-daemon-control.py`](../../scripts/test-daemon-control.py) runs the two built programs. It kills the daemon at random points during commands and starts it again, cuts the connection right after a Stop, fills the queue of waiting clients, stops the daemon while it starts, sends 32 commands at once, and compares the settings files and the Mac's settings before and after.
- [`signin-lab`](../../scripts/signin-lab/lab.py) stops and starts a daemon that launchd runs, also after a crash.

Does not prove: that a real Mac gets its own DNS servers back after a Stop. Every run above uses a fake Mac or has the macOS settings off.

## Open questions

- None. [0081](0081-the-daemon-keeps-running-what-should-run.md) decides that a `pmctl stop` outlasts a crash of the daemon.
