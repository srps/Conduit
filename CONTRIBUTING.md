# Contributing to Conduit

Thanks for considering a contribution. This guide covers how to build and run Conduit from source, how to test a change without touching the Conduit that serves your machine, and what a pull request needs.

If you are unsure whether a change fits, open a draft PR or an issue first. "Should we do this?" is a better conversation to have before the code than after.

## Product pillars

Every change is measured against these pillars. A proposed feature either lands under one of them or it doesn't ship. A change that fits none of them needs a short rationale for why it still belongs here. [`ROADMAP.md`](ROADMAP.md) tags each item with its pillars and adds an eighth, Open-source readiness.

| Pillar | What it means | How it's measured |
| --- | --- | --- |
| **Reliability** | No daily-driver regressions. Survives Wi-Fi, VPN, and captive-portal transitions. | Daily use. The `pm-sim` chaos suite is green. Zero "I had to restart it" moments per quarter. |
| **Security** | No secret leaks. PAC evaluation is sandboxed. Tunnel credentials can be rotated. | Reviewed threat model ([`docs/threat-model.md`](docs/threat-model.md)). Keychain audit. `Proxy-Authorization` is never logged. |
| **Efficiency** | Targets, not measured guarantees: under 40 MB RSS idle, under 3% CPU idle, under 50 ms added latency at p99. | Instruments profile under `pm-sim multi-100`. Long-run baseline. `scripts/perf-gate.sh` in CI. |
| **Observability** | Every routing, auth, failover, and health decision is a typed `RuntimeEvent`. | `ProxyOrchestratorSnapshot` is machine-consumable. NDJSON status stream. The agent harness asserts behaviour from events alone. |
| **Great UI** | The menu bar handles 90% of daily tasks. The main window follows the HIG. | Toggle the proxy, switch profile, test an upstream, and view health without opening the app. |
| **Daemon-first** | The runtime runs with no UI attached. The UI is a client. | `pm-proxy` serves traffic even with the GUI force-quit. |
| **Simulators & demos** | Every runtime behaviour is testable and demonstrable. | Every new behaviour ships with a `pm-sim` scenario. Demo mode shows the event stream live. |

## Where things are written down

- Priorities and status live in [`ROADMAP.md`](ROADMAP.md). Implementation rationale and acceptance criteria live in [`docs/planning.md`](docs/planning.md). Owner decisions live in [`docs/decisions/`](docs/decisions/README.md).
- The engineering discipline lives in [`docs/STYLE.md`](docs/STYLE.md): bound everything, assert invariants, emit structured events first, validate at the boundary, no silent failures, explicit resource lifetime, side effects behind protocols, security first, deterministic where possible.
- Agent and contributor guardrails (toolchain commands, import fences, judgment boundaries) live in [`AGENTS.md`](AGENTS.md). Humans and AI assistants both read that file first. It supersedes informal conventions.
- The module graph and request flow live in [`docs/architecture.md`](docs/architecture.md). Runtime events are catalogued in [`docs/events.md`](docs/events.md).

## Prerequisites

- macOS 26 (Tahoe) or later on Apple Silicon
- Xcode 27.2 or later. CI uses Xcode 27.2 and the package requires Swift tools 6.4. The standalone Command Line Tools lack XCTest.
- Git

## Build

In each Terminal window, point `DEVELOPER_DIR` at your full Xcode installation. Run these commands from the repository root.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcrun swift build
```

### Open in Xcode

Open the cloned `Conduit` package directory in Xcode. Swift Package Manager resolves the dependencies in `Package.resolved`. For a separate, bundled app, follow [Try a change in the app](#try-a-change-in-the-app).

## Run the headless proxy

Follow the [headless walkthrough](docs/getting-started.md#run-a-headless-proxy) to start `pm-proxy` on free ports, inspect it with `pmctl` and try an upstream. It leaves the system proxy, environment files, `/etc/resolver` and login items alone and makes no helper calls.

## Run the DNS forwarder on its own

The [standalone DNS walkthrough](docs/getting-started.md#run-the-dns-forwarder-on-its-own) sends a single query with `dig` to a test listener. Keep your Mac's DNS settings unchanged.

## Try a change in the app

Do not quit or replace the Conduit that is serving your machine to look at a change. A debug build has a dev mode that runs beside it over a fake machine and a scratch state directory. Nothing it does reaches the system proxy, the shell environment, the resolver files, the helper, or the Keychain through those injected collaborators.

The dev bundle `Conduit Dev.app` has its own ad-hoc-signed bundle identity and selects dev mode by itself:

```bash
./bundle-app.sh --dev
open -n -a "$PWD/Conduit Dev.app" --args --section dns --vpn utun4
```

An ordinary local bundle with an explicit `--dev` still works:

```bash
./bundle-app.sh
open -n -a "$PWD/Conduit.app" --args --dev --section dns --vpn utun4
```

Build-time `--dev` refuses `--install`, `--release`, and `--share`.

Dev mode still uses the real notification manager and network-path monitor. An app-bundle launch can request notification permission and post notifications. It also writes scratch files and can make network requests to configured endpoints. Use synthetic configurations on personal machines. The missing notification and network-monitor injection points are tracked in [`docs/archive/refactor-notes-2026-09-09.md`](docs/archive/refactor-notes-2026-09-09.md).

The dev instance shows the menu bar popover in a "Popover preview" panel for screenshots and the accessibility inspector. It opens the app window on the section you name, keeps a Dock icon, and badges its menu bar glyph with a dot, so you can tell it apart from the installed app.

Launch it with `open -n`, which starts a new instance instead of activating the installed app. Running the executable directly works from a terminal, but from a script or an agent session it has no window server access and shows nothing.

To try a local upstream, [start a headless proxy](docs/getting-started.md#run-a-headless-proxy) in another window. Set `state` to the directory it printed and pass the assigned port to the dev app.

```sh
state='/tmp/pm-XXXXXX'
port="$(plutil -extract proxyPort raw -o - "$state/ready.json")"
open -n -a "$PWD/Conduit Dev.app" --args --upstream "127.0.0.1:$port"
```

State lives under `$TMPDIR/conduit-dev`, or under `--dev-state-dir PATH`. The state directory's `proxy.log` says when the preview window and the app window came up, which is what a script checks instead of a screenshot.

## Build and install the app from source

**Installing quits and replaces the running Conduit.** If the installed app is serving your Mac, use the [dev bundle](#try-a-change-in-the-app) for testing. When you are ready to replace the app in `/Applications`, run the following command for an optimized build. Omit `--release` for a debug build.

```sh
./bundle-app.sh --release --install
```

To build a local bundle in the project directory without installing, run `./bundle-app.sh`. **Launch at login** needs the app in `/Applications`.

On first launch macOS may show a Gatekeeper warning ("cannot verify the developer"), because the app is not notarized. Release builds carry a self-signed certificate and local builds a self-signed or ad-hoc signature. Open **System Settings > Privacy & Security** and choose **Open Anyway**. You need to do this only once.

### Share a test build

To make an optimized test build for another Mac with the same architecture:

```bash
./bundle-app.sh --share
```

Send the ZIP under `.build/share/`. It keeps executable permissions and uses ad-hoc signing instead of the builder's local signing certificate. The app needs macOS 26 or later. This build is not notarized, so the recipient may need to approve it in **System Settings > Privacy & Security**. It does not install or replace the app on the builder's Mac. An existing helper pinned to a different signing identity refuses this build. Managed proxy and system DNS settings need helper v5. See [release installation](docs/release-installation.md) for the bundled installer and the signing-policy implications.

### Package a release

1. In the release PR, reconcile **Unreleased** in [the changelog](CHANGELOG.md) with the changes that landed. Call out any helper update, configuration or rollback requirements. Set `VERSION` and give the release a matching `## <version>` heading without a leading `v`. Keep a section for future unreleased work.
2. Run the [checks](#run-the-tests) and inspect the update notes. A missing version heading renders only the version number.

   ```sh
   python3 scripts/test-appcast-notes.py
   python3 scripts/appcast-notes.py "$(cat VERSION)"
   ```

3. Swift CI checks packaging on the release PR. To test the full Apple Silicon build before tagging, run [Release packages](.github/workflows/release.yml) manually on the release branch. It uses ad-hoc signing and creates no draft. To inspect the ZIP, disk image and checksums locally, run `bash scripts/package-release.sh` and look in `.build/share/`.
4. After the release PR merges, push the matching `v<version>` tag at the approved commit. The workflow uses the [release signing identity](docs/release-signing.md), signs the update feed and prepares a **draft** GitHub release. Check the [installation notes](docs/release-installation.md), asset names, checksums and feed before publishing.
5. Record installed validation on macOS 26 and 27, including Gatekeeper, helper acceptance on a managed Mac, interruption and relaunch, and recovery or rollback. The dev bundle and simulator cannot validate those installed behaviours.

Only the published package format (`bundle-app.sh --share --published`) sets `CFBundleVersion` to `VERSION`. Other builds use git history to decide which update the app should offer.

| Build history | Example bundle version | Update behaviour |
| --- | --- | --- |
| Includes the `v<VERSION>` tag | `0.8.0.3`, three commits after `v0.8.0` | Skips `0.8.0` and can update to `0.8.1` |
| Does not include the tag, or has no git history | `0.8.1local` | Can update to the published `0.8.1` |

## Set up the privileged helper from a source build

Managed system proxy and system DNS settings need helper v5. Resolver writes and the port-53 DNS relay also need admin authorization. After [installing the intended app](#build-and-install-the-app-from-source), install its helper.

```sh
sudo ./install-helper.sh
```

The install script finds the helper binary in the installed app bundle in `/Applications`, then the local bundle, then the build directory. It installs a LaunchDaemon that runs as root. The app talks to it over a Unix domain socket at `/var/run/io.github.srps.Conduit.Helper.sock`. After installation, proxy enable and disable, DNS changes, and the port-53 relay happen with no further admin prompts.

You can also install and uninstall the helper from the app, in **Settings > General > Privileged Helper**.

### Pin the helper to your build

Unless it is told which program to trust, the helper admits any process of the console user. To pin it to Conduit, create a local signing identity once, then build, install, and install the helper:

```bash
scripts/create-signing-identity.sh      # once; self-signed "Conduit Local Signing" in your login keychain
./bundle-app.sh --release --install     # signs with it and the hardened runtime
sudo ./install-helper.sh                # pins that certificate for the helper's callers
```

The pin continues to admit later builds signed with the same identity. A change to the helper binary still requires a reinstall. When the app carries the published release certificate (`Resources/release-signing.pem`, bundled beside `install-helper.sh`), the pin admits that certificate too, so GitHub releases keep working beside your local builds. See [release signing](docs/release-signing.md).

- `./install-helper.sh --print-caller-requirement /Applications/Conduit.app` shows the pin without installing anything.
- A pinned helper refuses an app signed ad-hoc, with a message that points here. Reinstalling the helper from an ad-hoc app removes the pin.
- `ConduitDaemon` is not bundled. To run it against a pinned helper, sign it as the pin expects: `codesign -f -o runtime -s "Conduit Local Signing" -i io.github.srps.Conduit.Daemon <path to ConduitDaemon>`.

### Update or remove the helper

> [!IMPORTANT]
> After a change to `Sources/ConduitHelper/`, or an app update that adds helper commands, reinstall the helper. `install-helper.sh` does not build, so build first.

```bash
sudo ./install-helper.sh
```

To remove the helper:

```bash
sudo ./uninstall-helper.sh
```

Location-scoped proxy and system DNS operations do not fall back to admin prompts when the helper is missing or outdated. Update the helper before you enable those settings.

### Read the logs

The helper logs to the unified log. The app mirrors its own log lines there under the same subsystem, so one query reads both processes in order:

```bash
/usr/bin/log show --predicate 'subsystem == "io.github.srps.Conduit"' --info --last 1d
```

Use `/usr/bin/log`, because zsh has a `log` builtin that shadows the command.

The app's own log file is `~/Library/Logs/Conduit/proxy.log`. It is on by default and rotates at 5 MiB, keeping three archives beside the live file.

## Run the tests

Run the XCTest suite with Xcode and account for expected skips in CI. The simulator exercises fault scenarios in `Sources/pm-sim/`. Use a scenario name for a focused run or `all` for the combined suite. The memory-growth scenario runs in its own process.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcrun swift test
xcrun swift run pm-sim kerberos-proxy-identity
xcrun swift run pm-sim all
xcrun swift run pm-sim memory-growth
```

Before pushing, run the repository's check selector.

```sh
scripts/check.py
```

It compares your branch, including uncommitted files, with `origin/main` and runs the checks those changes need. `--all` runs every check, `--list` shows what would run, and `scripts/check.py perf-gate` runs one. Each check's output is in `.build/checks/`. CI runs the same list from [`scripts/check.py`](scripts/check.py) ([decision 0064](docs/decisions/0064-one-list-of-checks.md)), plus the VPN models.

Preview the model jobs with `python3 formal/vpn-detection/check.py --ci-plan pull_request origin/main`. Pull requests and pushes to `main` check changed models with tlx alone. Checker upgrades, selected nightly checks, manual runs and releases also compare with TLC ([decision 0070](docs/decisions/0070-tlx-on-pull-requests-and-main.md)).

Coverage includes NTLM, PAC routing and CFNetwork PAC evaluation, the DoH DNS forwarder, DNS wire format and poisoning resistance, UDP and TCP relay forwarding, system DNS management, config migration, upstream failover, the circuit breaker and EWMA, direct-connect detection, event loop safety, the helper contract, keychain credential management, the metadata blocklist, tunnel exemption, IPv6 parsing, body buffering, the SNI parser (ClientHello parsing, hostname validation, and random-garbage false positives), DNS intercept rules, transparent proxy config, logging sanitization, local PAC serving, and autoproxy URL validation.

## Project structure

[`docs/architecture.md`](docs/architecture.md) has the full module graph, the dependency matrix, and what each target owns. [`docs/design-module-split.md`](docs/design-module-split.md) explains how the original monolith split into the kernel, auth, PAC, and platform targets. `Package.swift` is the authority. In short:

- `ProxyKernel` is the portable library with all non-UI, non-platform logic: proxy, PAC routing engine, DNS forwarding, UDP relay, tunnels, models, and the runtime event envelope. Its imports are fenced, as described below.
- `ProxyAuth` holds the NTLM and Kerberos authenticators, using GSS and CommonCrypto. `ProxyPAC` evaluates PAC files through macOS CFNetwork, for parity with Safari.
- `PlatformMac` is the macOS glue: Keychain, `networksetup`, `SMAppService`, `SCDynamicStore`, `NWPathMonitor`, the helper client, the `/etc/resolver` writer, and TLS-inspection diagnostics. It also holds the fakes the hosts run against in tests.
- `RuntimeEvents` holds the typed domain event values. `ConduitControl` is the control service behind every client. `ConduitRuntime` is the shared `RuntimeHost` that the app and `ConduitDaemon` compose.
- `ConduitShared` is the helper IPC contract, the daemon control protocol, and the domain-name grammar. `ProxyControlBridge` maps kernel snapshots to control-protocol types.
- `Conduit` is the macOS GUI app. `ConduitHelper` is the privileged LaunchDaemon for system proxy, DNS changes, and the port-53 UDP relay. `ConduitUpdater` is the nested self-updater and the only target that links Sparkle.
- `pm-proxy` is the headless proxy. It does not link `PlatformMac`, and the build is the test. The tools `pm-sim` (fault injection), `pm-dns` (standalone DoH forwarder), `pm-tunnel` (TCP forwarder), `pmctl` (control client), and the diagnostics `pm-vpn-check`, `pm-auth-check`, and `pm-tls-check` (TLS inspection and CA export) round out the executables.
- `ConduitTests` holds the automated regression tests.

Cross-target calls go through protocols in `Sources/ProxyKernel/Abstractions/`, listed in [the architecture doc](docs/architecture.md#abstractions-directory-the-seam). Kernel types use Swift's `package` access level, which makes them visible within the SwiftPM package but not outside it.

The kernel import allowlist is Foundation, Dispatch, the linked NIO modules, Darwin and Glibc, `RuntimeEvents` and `ConduitShared` for domain-name grammar. Apple platform frameworks belong behind protocols in `ProxyAuth`, `ProxyPAC`, or `PlatformMac`. CI enforces imports with [`scripts/check-kernel-imports.py`](scripts/check-kernel-imports.py), which asks the Swift compiler what each file imports in debug and release. Linking alone cannot enforce this fence. Naming `Process` in the kernel does not compile, and the script rejects a qualified `Foundation.Process` in the built object.

## Before you submit

1. **Fit a pillar.** Every change must serve at least one of the [product pillars](#product-pillars).

2. **Follow [`docs/STYLE.md`](docs/STYLE.md).**
   - Bound everything. No unbounded collections fed by network or timer input.
   - Assert invariants. Use `precondition` for bugs and `throws` for user errors.
   - Emit a structured `RuntimeEvent` before writing a log line.
   - Validate at the boundary and trust inside.
   - No silent failures.
   - Put side effects behind protocols.

3. **Add tests.** New runtime behaviour adds unit tests and a `pm-sim` scenario before it ships. The full suite must stay green on Xcode's toolchain (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test`).

4. **Never commit secrets.** No credentials, tokens, `.env` files, or unmasked auth headers in source or logs.

5. **Respect the import fence.** After `xcrun swift build`, run `DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" python3 scripts/check-kernel-imports.py`.

## PR process

1. Fork the repo and create a feature branch from `main`.
2. Make your changes in clear, atomic commits.
3. Make sure `scripts/check.py` passes locally.
4. Open a PR with:
   - A description of what changed and why
   - Which pillars the change serves
   - Any new test coverage
5. Wait for CI and a maintainer review. `main` takes a merge only when the `CI verdict` check passes, which waits for every job in `swift.yml` ([decision 0062](docs/decisions/0062-one-required-check-on-main.md)). A pull request that changes only documentation skips the Mac jobs ([decision 0063](docs/decisions/0063-documentation-skips-the-mac-jobs.md)). You can turn on auto-merge instead of watching the run.

## Code style

- Swift 6 concurrency (`async`/`await`, `Sendable`, actor isolation)
- `package` access for cross-target internal APIs
- No force-unwraps (`!`) outside tests
- Prefer `precondition` over `fatalError` for invariant violations
- See [`docs/STYLE.md`](docs/STYLE.md) for the full discipline

## Report issues

- **Security vulnerabilities.** See [`SECURITY.md`](SECURITY.md). Do not open a public issue.
- **Bugs.** Open a GitHub issue with reproduction steps.
- **Feature requests.** Open an issue that explains the use case and which pillar it serves.

## License

By contributing, you agree that your contributions are licensed under the [Apache License 2.0](LICENSE).
