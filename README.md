<div align="center">

<img src="docs/assets/conduit-icon-256.png" width="128" height="128" alt="Conduit app icon">

# Conduit

A macOS menu-bar proxy manager for corporate networks: Kerberos, NTLM, PAC, and upstream failover in one native app.

[![Latest release](https://img.shields.io/github/v/release/srps/Conduit?sort=semver)](https://github.com/srps/Conduit/releases/latest)
[![CI](https://github.com/srps/Conduit/actions/workflows/swift.yml/badge.svg?branch=main)](https://github.com/srps/Conduit/actions/workflows/swift.yml)
[![License](https://img.shields.io/github/license/srps/Conduit)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-black)

<img src="docs/assets/conduit-demo.gif" width="720" alt="Conduit's menu bar popover, then the Overview, Connections, Upstreams and Routing, and Events views of a running proxy">

</div>

## Why Conduit

Your company runs an explicit proxy that wants Kerberos or NTLM, a PAC file decides which hosts go where, and the VPN drops a few times a day. Browsers cope. Terminals, package managers, Docker, and Electron apps often do not. Conduit runs a local proxy on your Mac that handles the authentication for them, follows the PAC file, checks the health of every upstream, and moves traffic to a working route when the network changes. You can also use an HTTP upstream that requires no sign-in.

> I built Conduit out of my own necessity. Daily-driving macOS behind a corporate proxy, the constant proxy and VPN flakiness was a real drag, and I wanted one reliable tool that just worked whether I was on VPN or off it. PAC support and automatic proxy re-routing were my biggest pain point, so that's the core the rest is built around. Everything else (SOCKS5, DoH forwarding, tunnels, the menu-bar UI) started as nice-to-haves on top. It's open source in case it saves someone else the same trouble.

## Install

> [!IMPORTANT]
> Conduit runs on Apple Silicon Macs (M1 or later) with macOS 26 or later. Intel Macs are not supported.

**Homebrew**

For the newest release, check the [cask version](https://github.com/srps/homebrew-tap/blob/main/Casks/conduit.rb) or use the disk image below.

```bash
brew install --cask srps/tap/conduit
```

**Disk image.** Download the arm64 `.dmg` from [Releases](https://github.com/srps/Conduit/releases/latest), open it, and drag **Conduit** into **Applications**. No Xcode or Swift install is needed.

**From source.** Use Xcode 27.2 or later with Swift 6.4. Follow the [source guide](docs/getting-started.md) for a headless run or a development app that runs alongside your installed copy. To replace the installed app, see [build and install](CONTRIBUTING.md#build-and-install-the-app-from-source).

### First launch

> [!NOTE]
> Releases are signed with Conduit's self-signed release certificate ([release signing](docs/release-signing.md)) and are not notarized. If macOS blocks the first launch, open **System Settings > Privacy & Security** and click **Open Anyway**.

- **Setup.** If you have no enabled upstream proxy or PAC URL configured, **Set Up Conduit** walks you through sign-in, the local port and a test request. The [quick start](docs/quick-start.md) also covers switching from another proxy on port 3128.
- **Privileged helper.** Apps that connect to Conduit’s local port can run without it. To [manage macOS proxy settings, DNS or resolver files](docs/quick-start.md#do-you-need-the-privileged-helper), install the helper from **Settings > General**. It runs separately as a LaunchDaemon.
- **Upgrading to 0.8.1 with the helper installed?** In **Settings > General**, choose **Reinstall Helper** or **Update Helper** to get the resolver cleanup fix. The app update leaves the installed helper in place. See [helper compatibility](docs/release-installation.md#privileged-helper).
- **Updates.** Choose **Check for Updates…** in the Conduit menu or the menu bar popover. To check automatically, open **General > Updates**. You decide when to install.

See [release installation](docs/release-installation.md) for checksums, helper compatibility and rollback. [Agent setup](docs/agent-setup.md) gives commands for scripted setup.

## Features

| Routing and auth | Network resilience | DNS |
| --- | --- | --- |
| Kerberos (Negotiate) and NTLMv2 to the upstream | Upstream health probes, circuit breaker, and automatic recovery | Local DNS forwarder with DNS-over-HTTPS fallback |
| PAC evaluation through macOS CFNetwork, the engine Safari uses | Automatic retries for eligible `CONNECT` failures | Internal domains go to corporate DNS first |
| HTTP, HTTPS `CONNECT`, and SOCKS5 clients (IPv6 included) | Direct mode when off VPN and the upstreams are unreachable | Optional system DNS management with recovery on the next launch after a crash |
| `NO_PROXY` matching and `forceProxyHosts` overrides | VPN and network-change detection with PAC and DNS cache resets | Split DNS can follow the resolvers your VPN supplies |

| Menu bar and app | System integration | Advanced |
| --- | --- | --- |
| Menu bar glyph shows stopped, direct, proxied, or needs attention | macOS system proxy settings and local PAC serving | TCP tunnels and port forwards |
| Popover with switches, upstream lights, and the last three events | `HTTP_PROXY`, `HTTPS_PROXY`, and `NO_PROXY` for your shell | Gateway mode for Docker, VMs, and the LAN, with an allowed-client list |
| Filterable event list with copy buttons for LLM analysis | Split DNS through `/etc/resolver` | Transparent proxy for apps that ignore `HTTP_PROXY` (DNS intercept plus TLS SNI) |
| Optional global shortcut ⌃⌥⌘P to toggle the proxy | Login item, notifications, and config import and export | Credentials in the login keychain, never in plaintext |

Conduit reports routing, sign-in, failover, health and configuration decisions as runtime events. The app, `pmctl` and `pm-sim` use the same [event catalogue](docs/events.md).

<details>
<summary><strong>Full feature list</strong></summary>

### Core proxy

- Local HTTP proxy listener with configurable bind host and port
- NTLMv2 upstream authentication, compatible with corporate proxy infrastructure
- Kerberos (Negotiate) through the system GSS framework, with [proxy identity checks](docs/auth-architecture.md#kerberosauthenticator)
- **None** for upstream proxies that require no sign-in
- HTTPS tunneling via `CONNECT`
- Plain HTTP forwarding
- Bundled presets for generic setups, corporate proxy fleets, and self-hosted Squid
- Draggable upstream proxy ordering. The top-to-bottom order is saved as the failover priority.
- Upstream reachability probing without rewriting the configured priority order
- Automatic upstream failover with a bounded number of `CONNECT` attempts. A retry can select the same upstream again.
- Automatic direct-connect detection with a configurable TTL cache and progressive timeout backoff
- Off-VPN `directMode` that bypasses corporate upstreams when they are unreachable
- `NO_PROXY`-style matching for direct connections
- `forceProxyHosts` overrides for domains that must always use the upstream proxy
- Configurable connection timeout, direct-connect TTL, strict mode, and verbose logging

### PAC-aware routing

- Fetches and caches corporate PAC files. `http://` PAC URLs work through an ATS-safe curl fallback.
- Evaluates `FindProxyForURL()` through macOS CFNetwork, the OS-patched PAC engine Safari uses
- Keeps the PAC fallback-chain order (`PROXY -> PROXY -> DIRECT`) within the usable-route cap, which defaults to 32 and accepts 1 to 128. DIRECT is used only when policy permits and stays in the chain. See [PAC route admission](docs/pac-route-bounds.md).
- macOS evaluates PAC helper functions such as `dnsResolve()`, `isInNet()` and `shExpMatch()`.
- Upstream PAC routing toggle that turns PAC-based internal routing on or off without clearing the PAC URL
- Adaptive local PAC serving. macOS can point at `127.0.0.1:<localPACPort>/proxy.pac` while Conduit keeps the upstream PAC URL as its internal routing source.
- Works in manual proxy mode. The system proxy stays on localhost, so CLI tools work, and routing decisions still use PAC internally.

### DNS-over-HTTPS forwarder

- Local DNS forwarder on `127.0.0.1` with UDP and TCP support
- DNS cache with up to 2,048 entries, least-recently-used eviction and a 30-second limit for cached NXDOMAIN replies
- Internal domains (configurable) go through corporate DNS servers first
- External domains fall back to configurable DoH providers. The defaults are Cloudflare, Quad9, and Google.
- Conduit tries DoH directly and, when routing permits and the local proxy is running, through its own listener. The listener handles upstream authentication.
- DNS intercept rules with wildcard patterns, such as `*.cursor.sh`, that return a synthetic loopback IP for transparent proxying
- Optional **Manage system DNS** points macOS at the helper’s local port 53 relay. The relay forwards queries to Conduit. A periodic health check monitors that path.
- VPN-aware DNS reconciliation. When interfaces appear or disappear on VPN connect or disconnect, new interfaces are redirected to the forwarder and stale entries are pruned from saved state.
- Conduit saves the previous DNS settings before changing them. On Stop it attempts to restore them. After a crash the helper sends lookups to the network's own DNS servers, and the next launch restores the saved settings once it has checked that no other Conduit is running.
- Runs on its own as the `pm-dns` CLI or inside the app

### System integration

- macOS system proxy configuration via `networksetup`
- PAC toggle that turns automatic proxy configuration on or off without losing the PAC URL
- Shell environment variable management for `HTTP_PROXY`, `HTTPS_PROXY`, and `NO_PROXY`
- Split DNS support via `/etc/resolver`
- PAC file fetching and evaluation preview
- Login-item support
- Bundled `.app` wrapper script for local development builds
- Activation preflight that detects whether admin rights are needed before enabling or disabling
- No-op detection that skips privileged operations when the current state already matches
- Privileged helper daemon for one-time authorized system proxy, DNS management, and the DNS relay

### Reliability

- Connection pooling and keep-alive reuse
- Configurable health-check timeout (`connectionCheckTimeoutMS` in the config, default 2000 ms)
- Health checking and auto-recovery when upstream mode is active
- A slow origin behind a healthy upstream does not trip that upstream's circuit breaker on its own
- Stalled connection cleanup
- Hourly memory readings and warnings in Events when the app's memory footprint grows
- VPN and network change detection
- Port-retry logic on restart, so the proxy recovers cleanly after quick restarts

### UI

- Menu bar icon whose glyph carries the state (stopped, direct, proxied, needs attention), and a non-scrolling popover with the state line, switches for the proxy, DNS forwarder, and tunnels, upstream traffic lights, an activity line, the last three events, and Open, Restart, Copy Diagnostics, Check for Updates, and Quit
- One app window with a sidebar. It has Overview (module rows with switches, route, telemetry, and upstream health), Connections, Events, and one Configure section per subsystem (Proxy, Upstreams & Routing, Authentication, DNS, Tunnels, Shell Environment, General, Advanced). Each section pairs the subsystem's live state with its settings.
- Per-module error tracking. Proxy, DNS, and tunnel errors appear on their Overview rows. Other errors show in a dismissible banner.
- Inline validation on Configure sections, using the same validators as the config boundary
- Filterable event list with category chips (General, Proxy, PAC, Auth, Network, System, Tunnel), a level picker, text search, and copy buttons for LLM analysis
- **Set Up Conduit…** in the menu bar popover to import settings or edit and test a connection
- Keep-window-on-top option for demos and screen sharing
- Optional global shortcut (⌃⌥⌘P) to toggle the proxy from any app
- Notifications when run as an app bundle
- Config import and export
- Configuration files use [schema 2](docs/architecture.md#configuration). Conduit can migrate unversioned files and refuses newer schemas.

### Advanced

- SOCKS5 proxy server with IPv6 support (ATYP 4)
- Gateway mode (`0.0.0.0`) for Docker, VM, and LAN use
- Allowed-client list for gateway deployments
- Cloud metadata endpoint blocking in gateway mode, which prevents SSRF to `169.254.169.254`, link-local, and loopback addresses
- TCP tunnels and port forwards with local listener health checks
- Transparent TCP proxy for apps that bypass `HTTP_PROXY`, such as Cursor's `http2.connect()`. It combines DNS intercept, TLS SNI extraction, and an authenticated CONNECT tunnel, with Cursor preset rules in Settings.
- Configurable max upstream connections and inbound connection limits, with warn and reject thresholds
- Configurable HTTP request body limits. By default Conduit buffers up to 16 MiB in memory, spools larger bodies to disk and rejects bodies over 256 MiB.
- Verbose logging toggle. It gates stderr output. The in-app ring buffer always captures all levels.
- Optional file logging to `~/Library/Logs/Conduit/proxy.log`

### Security

- Credentials stored in the macOS login keychain (the traditional keychain, so no entitlements are required)
- The NT hash is derived once and stored in the keychain
- No plaintext password persistence
- Helper daemon socket restricted to the `root:staff` group, with `getpeereid` peer validation and an optional caller-signing pin
- `setAutoproxyURL` URL scheme validation (http and https only) to prevent PAC URL injection
- Dedicated CONNECT tunnel connections are exempt from the stalled-connection reaper, so active tunnels are not killed by mistake
- `Proxy-Authorization` and `Authorization` headers are masked in every log sink

</details>

## How it compares

Conduit is the only one of these that ships a native macOS app. proxydetox has a basic menu-bar app you build from source; the others are command-line tools. This table reflects each project's README or documentation as of November 2026.

| Tool | Native macOS UI | NTLM | Kerberos | PAC | SOCKS5 | Tunnels | Upstream failover |
| --- | :-: | :-: | :-: | :-: | :-: | :-: | --- |
| [px](https://github.com/genotrance/px) (Python) | - | ✓ | ✓ | ✓ | - | - | Comma-separated list. Retries a proxy blocked by repeated 407s. |
| [alpaca](https://github.com/samuong/alpaca) (Go) | - | ✓ | macOS only | ✓ | SOCKS5 upstreams from PAC, opt-in | - | PAC order. Goes direct while the PAC proxies are unreachable. |
| [proxydetox](https://github.com/kiron1/proxydetox) (Rust) | Build from source | - | ✓ (Negotiate) | ✓ | - | - | PAC order |
| [cntlm](https://github.com/versat/cntlm) (C) | - | ✓ | [versat fork](https://github.com/versat/cntlm) | [versat fork](https://github.com/versat/cntlm) | ✓ | ✓ | Tries each parent proxy in order. Goes direct while all are unavailable. |
| **Conduit** (Swift) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | Health probes, circuit breaker, and automatic recovery |

## Current limitations

- **Quitting interrupts connections.** The app still runs the proxy, DNS forwarder and tunnels. Closing the window keeps them running. Quitting stops them. The [production daemon](ROADMAP.md#next) is planned. For headless use, see [`pm-proxy` and `pmctl`](docs/getting-started.md#run-a-headless-proxy).
- **External edits require a reload.** Conduit does not watch its configuration files. When a save detects a conflict, **Overview > Reload from Disk** discards unsaved edits and reads the files again. Wait for it to finish before editing Settings.
- **SOCKS5 is for clients.** Conduit accepts SOCKS5 connections and uses HTTP proxies upstream. It skips unsupported `SOCKS` entries in [PAC results](docs/pac-route-bounds.md).
- **Gateway mode and DNS.** The DNS forwarder requires a loopback proxy address. You cannot enable it with a proxy listening on `0.0.0.0`.
- **Managed DNS can stay on after Stop.** If a network service still uses Conduit for DNS, the forwarder keeps running. Check Overview and retry Stop to restore the previous settings. If you change the port while managing DNS, [stop and restart DNS](docs/decisions/0053-keep-dns-serving-while-a-service-uses-it.md) to update the relay.
- **Some VPNs block public DNS.** If the VPN’s resolvers cannot resolve public names and neither [DNS-over-HTTPS route](docs/decisions/0052-no-doh-route-through-the-upstream.md) can reach a provider, public lookups can still fail.

## Contributing

Contributions are welcome. [`CONTRIBUTING.md`](CONTRIBUTING.md) covers building, the dev instance that runs beside your installed app, tests, the privileged helper from a source build, and the [product pillars](CONTRIBUTING.md#product-pillars) every change is measured against. [`docs/architecture.md`](docs/architecture.md) has the module graph. [`AGENTS.md`](AGENTS.md) holds the guardrails that humans and AI assistants both follow. To report a vulnerability, see [`SECURITY.md`](SECURITY.md).

Planned work lives in [`ROADMAP.md`](ROADMAP.md), and shipped changes in [`CHANGELOG.md`](CHANGELOG.md).

## License

[Apache License 2.0](LICENSE). Third-party notices are in [`NOTICE`](NOTICE).
