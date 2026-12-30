# 0079: Quit leaves the proxy running, and the menu says so

- Date: 2026-12-30
- Decision: accepted (owner, 2026-12-30, #587)
- Implementation: planned
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

Today Conduit's menu bar icon belongs to the program that runs the proxy, so Quit stops both. Once the daemon runs the proxy ([0002](0002-daemon-first-ownership.md)), the app is only a client, and Quit disconnects it ([0015](0015-save-before-apply.md)).

A daemon has no icon. After a Quit or an app crash the proxy goes on serving with nothing on screen to show it, and nothing to click to open the app. The owner asked whether the daemon could appear in the menu bar for that reason.

## Decision

1. The daemon has no icon. The menu bar icon belongs to the app.
2. The menu has two ways out. **Quit** closes the app and says that the proxy keeps running. **Stop Proxy and Quit** stops the proxy first and then closes the app.
3. macOS opens the app again after a crash. It does not after the user chose Quit.
4. Setup suggests opening Conduit at login, so that the icon is there whenever the daemon is.

## Alternatives

- **The daemon shows the icon.** It would then need AppKit and a connection to the window server. A fault there would stop the proxy, which is what the daemon exists to prevent.
- **A third program only for the icon.** It adds a program to install, sign, update and connect. The app already has the icon.
- **Quit always stops the proxy.** Updating or restarting the app would then interrupt the network, as it does today.

## Consequences

- A user who only knows Quit finds that the proxy still runs. The wording in the menu has to carry that, so it is part of the decision.
- A user who quits and has not turned on opening at login has no icon until they open the app again. `pmctl` still shows the state.

## Invariants and verification

- Quit sends the daemon no command. HTTP, SOCKS5, DNS and tunnel traffic continues through it.
- Stop Proxy and Quit does not close the app while the Stop has failed or has no answer.
- A crash brings the icon back, and a Quit does not.

This needs tests of both menu items against a fake daemon, and one owner check on an installed build.

The design is disproved if macOS cannot restart the app after a crash without also restarting it after a Quit.

## Implementation evidence

None yet. It belongs to the step in which the app becomes a client of the daemon.

Does not prove: anything about the menu or about how macOS restarts the app.

## Open questions

None.
