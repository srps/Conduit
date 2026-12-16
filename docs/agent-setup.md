# Agent setup

Commands for an agent or a script that installs and configures Conduit for a user. People should use the [quick start](quick-start.md); contributors who build from source should use [getting started](getting-started.md).

Example values in this page: the organization's proxy is `proxy.example.com:8080`, and Conduit serves `127.0.0.1:3128`.

## Rules

- Never stop, kill or replace a Conduit that is running. It serves the Mac's proxy. Check first: `pgrep -x Conduit`.
- Never stop another program that holds the port. Report it to the user, or use another port.
- Never put a password in `config.json`, a command line or a log. NTLM passwords go into the app's setup or Settings, which store only their hash in the login keychain.
- Never run `./bundle-app.sh --install` from an agent session; it quits and replaces the running Conduit. To test a source build, use the dev instance: `./bundle-app.sh --dev`, then `open -n -a "$PWD/Conduit Dev.app" --args --dev-state-dir "$(mktemp -d /tmp/cw-XXXX)"`. It uses its own state and ports.

## 1. Install

```sh
brew install --cask srps/tap/conduit
```

Without Homebrew, download `Conduit-<version>-arm64.dmg` and its `.sha256` from the [latest release](https://github.com/srps/Conduit/releases/latest), check the checksum with `shasum -a 256 -c`, and copy `Conduit.app` into `/Applications`. Requirements: Apple Silicon, macOS 26 or later.

The first launch may need the user to click **Open Anyway** in **System Settings > Privacy & Security**. An agent cannot do this step.

## 2. Check the port

```sh
lsof -nP -iTCP:3128 -sTCP:LISTEN
```

| Output | Meaning | Next step |
| --- | --- | --- |
| Nothing, exit status 1 | The port is free | Continue |
| A `Conduit` line | Conduit already serves it | Stop. Conduit is set up; go to step 5 |
| Another command | Another local proxy holds it | Ask the user to stop it, or set `localPort` to a free port in step 3 |

To find a free port, repeat the check for `3129`, `3130` and so on.

## 3. Write the configuration

Conduit reads its configuration from `~/Library/Application Support/Conduit/config.json` at launch. Write it only while Conduit is not running; a running Conduit replaces the file on its next save. Fields that you leave out take their defaults.

```json
{
  "schemaVersion": 2,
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
  "authMode": "systemNegotiated",
  "localHost": "127.0.0.1",
  "localPort": 3128
}
```

| Field | Meaning |
| --- | --- |
| `schemaVersion` | The file format. Use `2`. Conduit refuses a file newer than it understands. |
| `upstreams` | The organization's proxies, tried in `priority` order (lowest first). |
| `upstreams[].id` | Any UUID, unique in the list. Generate one with `uuidgen`. |
| `upstreams[].name` | A label for the UI. May be empty. |
| `upstreams[].host`, `port` | The proxy's host name or IP address, and its port. |
| `upstreams[].enabled` | `false` keeps the entry but sends no traffic to it. |
| `authMode` | `systemNegotiated` sends a Kerberos token from the user's ticket with each HTTPS request, falling back to NTLM with a saved password; with neither, requests fail. `ntlmv2` uses `username` and `domain` and a password saved in the app. `none` sends no credentials, for a proxy that asks for none; a `407` then reaches the client, and Conduit 0.7.0 and earlier refuse to load the file. |
| `localHost`, `localPort` | Where Conduit listens. Keep `127.0.0.1` unless the user asks for gateway mode. |

For a PAC file instead of a fixed proxy, leave `upstreams` empty and add `"pacURL": "http://pac.example.com/proxy.pac"` and `"pacRoutingEnabled": true`.

A file a user exported from Conduit (**Settings > General > Export**) has the same format.

Then validate the JSON:

```sh
python3 -m json.tool "$HOME/Library/Application Support/Conduit/config.json" > /dev/null && echo valid
```

## 4. Apply

```sh
open -a Conduit
```

With an upstream or a PAC URL in the configuration, Conduit does not open its setup window. Ask the user to start the proxy from the menu bar icon, or to turn on **Launch at login** in **Settings > General** so it starts with them.

macOS proxy settings, shell variables and the login item are in `platform.json`, beside `config.json`. Change them through the app; **Point macOS at Conduit** also needs the privileged helper, which needs an administrator.

## The privileged helper

Skip it for the drop-in case: apps that already use `127.0.0.1:3128` need no helper. Check whether it is installed:

```sh
test -x /Library/PrivilegedHelperTools/io.github.srps.Conduit.Helper && echo installed || echo absent
```

It is needed only for these Settings features:

- **Manage macOS proxy settings** (**Point macOS at Conduit** in the setup).
- **Manage system DNS**, including the port 53 relay and taking over the VPN's DNS.
- **Manage /etc/resolver split DNS**.
- **DNS Intercept + Transparent Proxy**, and names for tunnels.

Installing needs an administrator, so ask the user. Either **Settings > General > Install Helper**, or:

```sh
sudo /Applications/Conduit.app/Contents/Resources/install-helper.sh --source installed
```

To remove it: **Settings > General > Uninstall Helper**, or:

```sh
sudo /Applications/Conduit.app/Contents/Resources/uninstall-helper.sh
```

[Release installation](release-installation.md) covers the helper's signing pin.

## 5. Verify

```sh
curl --noproxy '' -sS -o /dev/null -w 'CONNECT=%{http_connect} HTTP=%{http_code}\n' -x http://127.0.0.1:3128 https://example.com/
```

Use the `localPort` you chose. `--noproxy ''` stops a `NO_PROXY` variable from sending the request around Conduit.

Expected output: `CONNECT=200 HTTP=200`. `CONNECT=407` means the organization's proxy refused the credentials, and `CONNECT=502` that Conduit could not reach it. `curl: (7)` means nothing listens on the port, so the proxy is not running.

The runtime's state:

```sh
python3 -c 'import json,os; s=json.load(open(os.path.expanduser("~/Library/Application Support/Conduit/snapshot.json"))); print(s["runtimeStatus"]["state"], s["bindings"]["proxyHost"], s["bindings"]["proxyPort"])'
```

Expected output: `running 127.0.0.1 3128`.

## 6. Read the events

Conduit writes one JSON event per line to `~/Library/Application Support/Conduit/events.ndjson` (the older half in `events.ndjson.1`). Each line has `timestamp` (Unix seconds), `kind`, `event` and `detail`. The [event catalogue](events.md) lists every name.

```sh
tail -n 50 "$HOME/Library/Application Support/Conduit/events.ndjson" | grep -E '"event": ?"(auth|upstream|lifecycle)\.'
```

Events that explain a failed check:

| Event | Meaning |
| --- | --- |
| `auth.kerberos_failed` | No usable Kerberos ticket. The user runs `kinit` or connects to the organization's network. |
| `auth.credentials_unavailable` | NTLM mode without a saved password. |
| `upstream.tunnel_failed`, `upstream.exchange_failed` | The organization's proxy refused or did not answer. Check `host` and `port`. |
| `lifecycle.module_settled` with `module=proxy` and an outcome other than `started` | The proxy did not start, for example because another program holds `localPort`. Repeat step 2. |

The human-readable log is `~/Library/Logs/Conduit/proxy.log`. The setup window's own `setup.*` events are not in `events.ndjson`; they appear in the app's **Events** view and as `Setup:` lines in `proxy.log`.

## Headless check without the app

From a source checkout, `pm-proxy` runs the same proxy with its own state and touches nothing on the Mac: no system proxy, no shell files, no DNS settings. `pmctl` drives it.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun swift build --product pm-proxy && xcrun swift build --product pmctl
bin="$(xcrun swift build --show-bin-path)"
dir="$(mktemp -d /tmp/pm-XXXX)"
cp config.json "$dir/"
"$bin/pm-proxy" --state-dir "$dir" --port 0 --dns-port 0 --status-interval 2 > "$dir/status.ndjson" 2>&1 &
for _ in $(seq 50); do [ -f "$dir/ready.json" ] && break; sleep 0.2; done
"$bin/pmctl" --state-dir "$dir" status
```

`--port 0` picks a free port; `pmctl status` names it.

Keep the state directory path short; it holds a control socket. The installed app does not serve `pmctl`.

## Roll back

1. Ask the user to turn the proxy off and quit Conduit from its menu. Conduit restores the macOS proxy and DNS settings it changed.
2. Restore the previous `config.json`, if you kept a copy, or delete it to return to the setup window at the next launch.
3. Start the previous local proxy again, the way it was started before.
4. To remove Conduit, drag it from Applications to the Trash. If the user installed the privileged helper, remove it first, as in [The privileged helper](#the-privileged-helper). Settings stay in `~/Library/Application Support/Conduit`.
