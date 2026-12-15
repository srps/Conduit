# 0060: First-run setup: when it appears, and a held port is never taken

- Date: 2026-12-15
- Decision: accepted (owner, 2026-12-15, #389)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

The owner asked for Conduit to be "trivially easy to set up and try out" on 2026-12-15, with a setup window of a few screens that ends in a proxy verified on screen. PR #389 records the request.

## Context

The target user runs a local proxy helper today on 127.0.0.1:3128 that authenticates with Kerberos to an upstream proxy on port 8080, and the system proxy and their apps already point at 127.0.0.1:3128. They want to try Conduit as a drop-in replacement without its advanced features.

Before this change a new install opened in the menu bar with no upstream, and the only first-run sheet asked for an NTLM password when the configuration used NTLM without one. Nothing tested the result.

Two choices in the request are product decisions rather than code details: when the setup offers itself, and what Conduit does when another program already holds the local port.

## Decision

1. **When it appears.** At launch, once the runtime has opened, the setup window opens when the saved configuration has no enabled upstream and no PAC URL (`FirstRunSetup.isNeeded`). It never opens at launch otherwise. **Set Up Conduit…** in the menu bar popover and the app menu opens it at any time. Skipping or closing it changes nothing it has not already saved. A skip, or **Done** on the summary, is remembered in `setup-state.json` beside the configuration (owner, 2026-12-15): from then on the setup opens only from **Set Up Conduit…**. The record is app state, not part of `config.json`, so an exported configuration never carries it. An unreadable record offers the setup again and says why (`setup.state_unreadable`). Closing the window by quitting Conduit is not a skip.
2. **The screens.** Start (import a colleague's exported file through the startup load's gate, or set up by hand), the upstream (one proxy host and port, default 8080, or a PAC URL), sign-in (Kerberos, recommended, with the ticket's presence shown; or NTLM with the password's hash saved to the login keychain), the local port (default 3128), the test, the options and a summary. A manual run edits the first enabled upstream in place or adds one, so a re-run keeps every other upstream. An imported file's upstreams stand.
3. **A held port is never taken.** Before the test, the setup asks whether anything already serves the local port on 127.0.0.1, and names the process when this user can see it. Conduit's own running proxy on that port counts as free. When another program holds it, the setup offers two ways on: stop that program yourself and check again, or use the first free port after it, which it suggests. Conduit never stops, signals or kills another process.
4. **The test.** The test saves the configuration through the editor, starts the proxy with the menu's own saved Start unless it already runs, and fetches the Browser Test URL (default `https://example.com/`) through the local proxy. A proxy challenge is refused, never handed to macOS (decision 0045). A failure names the stage that failed and what to do. The runtime's `auth.*`, `pac.refresh_failed` and `upstream.*` events seen during the test name the stage before the fetch's own error does. A proxy that already runs counts as started only when the runtime took the saved configuration: one that blocks a start is saved only, so the test fails at the start stage and names the blocker instead of fetching through the old settings. The user may continue past a failed test.
5. **Options.** Start at login is on by default on a first run. Point macOS at Conduit and Terminal variables are off by default. The setup states that the first needs the privileged helper, and that apps already set to 127.0.0.1:3128 need nothing; the helper's status and install button show only while that switch is on. The login item is written on its own, after the other switches are saved (decision 0015).
6. **Events.** Every decision is a `setup.*` event in the `config` kind, recorded before its log line and catalogued in [`events.md`](../events.md).
7. **Owner choices (2026-12-15).** On review of PR #389 the owner decided the questions it left open:
   - A skip is remembered, and so is a finished setup (item 1).
   - Launch at login stays on by default on a first run.
   - [`agent-setup.md`](../agent-setup.md) keeps verifying with `curl -x`, `snapshot.json` and `events.ndjson`, because the installed app does not serve `pmctl`.
   - The NTLM password sheet stays as it is; folding it into the setup is later work.
   - Conduit gets a real `none` sign-in mode, which sends no credentials, and the setup offers it. It is implemented in a follow-up PR, which updates this record (item 8).
   - The setup shows the privileged helper only while **Point macOS at Conduit** is on. The [quick start](../quick-start.md) and [agent setup](../agent-setup.md) say when the helper is needed, and the app bundle carries `uninstall-helper.sh` beside `install-helper.sh`.
8. **The `none` sign-in mode (#NONE_PR).** `AuthenticationMode.none` sends no `Proxy-Authorization`, Negotiate or NTLM, and reads no Kerberos ticket or saved password. The setup offers it last, as **None**, with the note "Only if your proxy does not ask you to sign in."; Settings > Authentication offers it and hides the credential fields while it is chosen. When the upstream answers 407, Conduit passes it on: a plain request gets the upstream's 407 response, and a CONNECT is answered 407 instead of 502. Each 407 reports `auth.sign_in_required`, at most once a minute per upstream, suggesting Kerberos or NTLM. A health check that gets the 407 is unhealthy with HTTP 407. Because nothing is offered, the factory does not require the endpoint to be a configured upstream. The 407 reaches the client without `Proxy-Authenticate`, because Conduit does not forward a client's `Proxy-Authorization`. A CONNECT's 407 ends the attempt: it does not fail over to another upstream or to a PAC's DIRECT, and it does not count against the circuit breaker. Under None a pooled socket that signed in under another mode is closed instead of reused, and proxy start reads no saved password. The setup's test reads a 407 under None as the sign-in stage and points at Kerberos or NTLM.
   - **Compatibility.** The configuration stores the mode as `"authMode": "none"`. Conduit 0.7.0 and earlier do not know that value, so they fail the whole load: the app starts nothing, keeps every byte of the file, records `config.load_rejected` and shows "Cannot load …/config.json. The configuration is not valid Conduit JSON. Repair the file and retry; no replacement configuration was applied. Restart Conduit after repairing the file." `pm-proxy`, `pm-dns` and `pm-tunnel` write the same event to stderr and exit. Importing such a file into 0.7.0 shows the same reason and leaves the current configuration unchanged. No data is lost, so there is no migration layer: to go back to 0.7.0, choose Kerberos or NTLM first, or set `authMode` in the file.

## Alternatives

- **A "None" sign-in choice**, which the request listed. Conduit has no authentication mode that sends nothing: `systemNegotiated` sends its first Negotiate token with every CONNECT, so with no Kerberos ticket and no NTLM password the tunnel fails before an unauthenticated proxy is reached. Offering it would save a choice that cannot work. A real `none` mode is a configuration schema change for the owner to decide. The owner chose one (item 7), and item 8 describes it.
- **Offer the setup at every launch while nothing is configured.** The first version did this, because remembering a skip in the preferences file crosses the private editor's wire codec, its schema and its bounds (decisions 0018, 0024 and 0026). The owner chose to remember the skip; a separate app state file does it without touching that codec.
- **Stop the other proxy for the user.** Conduit cannot know that the holder is the proxy being replaced, and stopping another program's service is outside what a user-mode app should do unasked.
- **Choose a free port silently.** Apps and the system proxy already point at the old port, so a silent change would leave them pointing at nothing once the old proxy stops.
- **A SwiftUI sheet on the app window**, as the NTLM password sheet is. A window presented by AppKit comes up for every kind of launch (see `DevLaunch`), and it leaves the app window closed for a user who only wants the menu bar.

## Consequences

- A new install offers a guided path to a tested proxy. A re-run from the menu works over a configured Conduit.
- The setup adds three read-only checks behind PlatformMac protocols with fakes: `klist --test`'s exit status, a loopback connect with a `libproc` lookup of the holder, and one `HEAD` through the local proxy.
- The NTLM password sheet stays for **Run Setup…** under Authentication. At launch it is shown only when the setup is not.

## Invariants and verification

- The setup opens at launch exactly when no upstream is enabled and no PAC URL is set: `FirstRunSetupTests` and the AppState harness scenarios in `FirstRunSetupHarnessTests`.
- No code path signals another process. The port check only connects to 127.0.0.1 and reads the process table (`SystemLocalPortInspector`).
- A skipped setup writes nothing but its own record, and a relaunch after a skip does not open it: `FirstRunSetupHarnessTests`.
- The test's Start is the saved Start, so the runtime runs what the files hold (decision 0037).
- Under `none` no request carries `Proxy-Authorization`. A 407 reaches the client as 407 and fires `auth.sign_in_required`, and an upstream that needs no sign-in serves: `NoSignInModeTests`, and the pm-sim scenarios `auth-none-no-sign-in` and `auth-none-407`. The mode survives the configuration file and the private editor's frame: `NoSignInModeTests` and `PrivateConfigBridgeTests`.

## Implementation evidence

- Flow model and diagnosis: [`FirstRunSetup.swift`](../../Sources/Conduit/App/FirstRunSetup.swift); controller: [`FirstRunSetupController.swift`](../../Sources/Conduit/App/FirstRunSetupController.swift); window: [`FirstRunSetupView.swift`](../../Sources/Conduit/Views/FirstRunSetupView.swift).
- Checks and fakes: [`SetupProbes.swift`](../../Sources/PlatformMac/SetupProbes.swift), `FakeKerberosTicketCheck`, `FakeLocalPortInspector`, `FakeProxiedFetchProbe` and `FakeSetupStateStore` (the remembered close, behind `SetupStateStoring`) in [`PlatformFakes.swift`](../../Sources/PlatformMac/PlatformFakes.swift).
- Tests: [`FirstRunSetupTests.swift`](../../Tests/ConduitTests/FirstRunSetupTests.swift) and [`FirstRunSetupHarnessTests.swift`](../../Tests/ConduitTests/FirstRunSetupHarnessTests.swift).
- The `none` mode: `NoSignInAuthenticator` in [`ProxyAuthenticator.swift`](../../Sources/ProxyKernel/Abstractions/ProxyAuthenticator.swift), the factory in [`AuthenticatorFactory.swift`](../../Sources/ProxyAuth/AuthenticatorFactory.swift), the handshakes in [`ConnectionPool.swift`](../../Sources/ProxyKernel/Proxy/ConnectionPool.swift) and [`CONNECTHandler.swift`](../../Sources/ProxyKernel/Proxy/CONNECTHandler.swift); tests in [`NoSignInModeTests.swift`](../../Tests/ConduitTests/NoSignInModeTests.swift); scenarios in [`NoSignInScenarios.swift`](../../Sources/pm-sim/NoSignInScenarios.swift).

Does not prove: `none` against a real proxy that needs no sign-in, the setup against a real Kerberos proxy, a TLS-inspecting network, or the installed app's first launch through Gatekeeper.

## Open questions

- When to fold the NTLM password sheet into the setup (Owner choices).
