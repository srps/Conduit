# Getting Started from source

This guide is for contributors: it builds Conduit from source and runs it headless or as an app. To install a release and set it up, see the [quick start](quick-start.md). Agents and scripts that configure an installed Conduit should use [agent setup](agent-setup.md).

## Prerequisites

- **macOS 26** (Tahoe) or later
- The **Xcode 26.6+ toolchain**, the version CI builds with — its Command Line Tools are enough to build; running the test suite needs **Xcode 26.6+** itself (XCTest ships with Xcode)
- An upstream proxy to authenticate against (or just use it as a local forwarding proxy)

## Build from Source

```bash
git clone https://github.com/srps/Conduit.git
cd Conduit
swift build
```

The first build fetches SwiftNIO and takes ~60–90 seconds. Subsequent builds are incremental.

## Option A: Headless Proxy (CLI)

Run the proxy as a standalone daemon — no GUI, no system side effects:

```bash
swift run pm-proxy --port 3128 --state-dir /tmp/pm-proxy
```

This starts:
- HTTP/SOCKS5 proxy on `localhost:3128`
- NDJSON status stream to stderr (every 2 seconds by default)

Test it works:

```bash
curl -x http://localhost:3128 https://httpbin.org/ip
```

### Configure an Upstream Proxy

Create a config file at `/tmp/pm-proxy/config.json`:

```json
{
  "schemaVersion": 2,
  "localPort": 3128,
  "upstreams": [
    {
      "id": "6F1C2B0E-6D7A-4C59-9C8E-0E5E8C1F2A01",
      "name": "",
      "host": "proxy.example.com",
      "port": 8080,
      "enabled": true,
      "priority": 0
    }
  ],
  "authMode": "systemNegotiated"
}
```

[Agent setup](agent-setup.md#3-write-the-configuration) explains each field.

Then run with that state dir:

```bash
swift run pm-proxy --state-dir /tmp/pm-proxy
```

### Auth Modes

| Mode | What it does |
|------|-------------|
| `systemNegotiated` | Kerberos from your ticket, with NTLM fallback. Conduit answers only when the proxy asks, so it also suits a proxy that asks for nothing |
| `ntlmv2` | NTLMv2 only; requires a password saved in the app |

For Kerberos, ensure you have a valid ticket:

```bash
klist  # check existing tickets
kinit your.username@YOUR.REALM  # if none exist
```

## Option B: GUI App

Build and install the app bundle:

```bash
./bundle-app.sh --install
```

This installs `Conduit.app` to `/Applications`. Launch it from Spotlight or Launchpad.

On first launch, macOS may show a Gatekeeper warning because the app is ad-hoc signed. Right-click → **Open** → click **Open** in the dialog. This is only needed once.

### First-Time Setup

When no upstream and no PAC URL are configured, the app opens **Set Up Conduit**: the upstream, sign-in, local port, a test through the proxy, and the login and system options. The [quick start](quick-start.md#3-follow-the-setup) describes each screen. **Set Up Conduit…** in the menu bar popover opens it again.

### Privileged Helper (Optional)

System proxy changes, DNS management, and the port 53 relay require admin. By default the app prompts each time. To eliminate repeated prompts:

```bash
sudo ./install-helper.sh
```

This installs a LaunchDaemon that handles privileged operations.

To have the helper admit only Conduit itself, not any program running as you, sign the app with a local identity before installing the helper. Once, as yourself:

```bash
scripts/create-signing-identity.sh
```

It asks you for a one-time transfer passphrase, then macOS asks for it once more when importing the key into your login keychain.

Then rebuild and reinstall the app (`./bundle-app.sh --install` signs with that identity and the hardened runtime) and rerun `sudo ./install-helper.sh`: it pins the app's signing certificate. App updates signed with the same identity keep working without reinstalling the helper. An ad-hoc signed app leaves the helper unenforced and the install says so.

Remove it with:

```bash
sudo ./uninstall-helper.sh
```

## Option C: Standalone DNS Forwarder

Run just the DNS-over-HTTPS forwarder:

```bash
swift run pm-dns --minimal --port 5353 --verbose
```

Point your system DNS at `127.0.0.1:5353`. Internal domains go through corporate DNS; external domains resolve via DoH (Cloudflare, Quad9, Google).

## Verify Everything Works

```bash
# HTTP request through proxy
curl -x http://localhost:3128 https://httpbin.org/ip

# HTTPS CONNECT tunnel
curl -x http://localhost:3128 https://www.google.com -I

# Check proxy status (if running pm-proxy with --status-interval)
# The NDJSON stream shows connection counts, upstream health, etc.
```

## Architecture

```
Conduit/
├── Sources/
│   ├── ProxyKernel/       — portable core (Foundation + NIO only)
│   ├── ProxyAuth/         — Kerberos/NTLM (GSS + CommonCrypto)
│   ├── ProxyPAC/          — PAC evaluator (CFNetwork)
│   ├── PlatformMac/       — macOS glue (Security, SystemConfiguration…)
│   ├── Conduit/      — SwiftUI GUI app
│   ├── pm-proxy/          — headless CLI daemon
│   ├── pm-dns/            — standalone DoH forwarder
│   ├── pm-sim/            — fault-injection simulator
│   └── pmctl/             — control CLI for the daemon
└── Tests/
    └── ConduitTests/ — 1,100+ tests
```

See [`docs/architecture.md`](architecture.md) for the full module graph and design rationale.

## Next Steps

- [`docs/architecture.md`](architecture.md) — module graph, dependency invariants
- [`docs/STYLE.md`](STYLE.md) — engineering discipline
- [`CONTRIBUTING.md`](../CONTRIBUTING.md) — how to contribute
- [`ROADMAP.md`](../ROADMAP.md) — what's planned next
