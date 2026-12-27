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

For a manual install, download `Conduit-<version>-macOS26-arm64.dmg` and `Conduit-<version>-macOS26-arm64.sha256` from the [latest release](https://github.com/srps/Conduit/releases/latest). [Verify the disk image](quick-start.md#verify-a-download) and copy `Conduit.app` into `/Applications`. The app requires Apple Silicon and macOS 26 or later.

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

Conduit reads `~/Library/Application Support/Conduit/config.json` at launch. Only write the file while the app is closed. For an existing installation, keep a backup and preserve settings outside the requested change. For a new installation, create the parent directory and adapt this example. Omitted fields take their defaults.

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
| `authMode` | `systemNegotiated` uses a Kerberos ticket, with NTLM fallback when eligible and saved credentials are available. `ntlmv2` requires a user name, domain and credentials saved in the app. `none` sends no credentials and passes a proxy's `407` challenge back to the client. Releases through 0.7.0 cannot read `none`. |
| `localHost`, `localPort` | Where Conduit listens. Keep `127.0.0.1` unless the user asks for gateway mode. |

For a PAC file instead of a fixed proxy, leave `upstreams` empty and add `"pacURL": "http://pac.example.com/proxy.pac"` and `"pacRoutingEnabled": true`.

A file a user exported from Conduit (**Settings > General > Export**) has the same format.

Check the JSON syntax. Conduit checks the schema and field values when it loads the file.

```sh
python3 -m json.tool "$HOME/Library/Application Support/Conduit/config.json" > /dev/null && echo valid
```

## 4. Apply

```sh
open -a Conduit
```

With an enabled upstream or a PAC URL in the configuration, Conduit does not open its setup window. Ask the user to start the proxy from the menu bar. **Launch at login** in **Settings > General** opens the app when the user signs in.

Preferences for macOS proxy settings, shell variables and the login item live in `platform.json` beside `config.json`. Change them through the app. **Point macOS at Conduit** requires the privileged helper.

## The privileged helper

Apps that already use `127.0.0.1:3128` need no helper. To check for the installed binary, run the following command.

```sh
test -x /Library/PrivilegedHelperTools/io.github.srps.Conduit.Helper && echo installed || echo absent
```

Check helper status in **Settings > General** for the following features.

- **Manage macOS proxy settings** (**Point macOS at Conduit** in the setup).
- **Manage system DNS**, including the port 53 relay and taking over the VPN's DNS.
- **Manage /etc/resolver split DNS**.
- **DNS Intercept + Transparent Proxy**, and names for tunnels.

Installation requires an administrator. Ask the user to choose **Install Helper** in Settings or run the bundled installer.

```sh
sudo /Applications/Conduit.app/Contents/Resources/install-helper.sh --source installed
```

For removal, choose **Uninstall Helper** in Settings or run the bundled uninstaller.

```sh
sudo /Applications/Conduit.app/Contents/Resources/uninstall-helper.sh
```

[Release installation](release-installation.md) covers the helper's signing pin.

## 5. Verify

```sh
curl --noproxy '' -sS -o /dev/null -w 'CONNECT=%{http_connect} HTTP=%{http_code}\n' -x http://127.0.0.1:3128 https://example.com/
```

Use the `localPort` you chose. `--noproxy ''` stops a `NO_PROXY` variable from sending the request around Conduit.

A successful request prints `CONNECT=200 HTTP=200`. A `407` means the proxy asked for sign-in. Check the authentication mode and the [events](#6-read-the-events). A `502` can have several causes, including a failed connection or a rejected identity proof. If curl cannot connect to the local port, check the listener and port in step 2.

To check the last saved runtime snapshot, run the following command after the proxy starts.

```sh
python3 -c 'import json,os; s=json.load(open(os.path.expanduser("~/Library/Application Support/Conduit/snapshot.json"))); print(s["runtimeStatus"]["state"], s["bindings"]["proxyHost"], s["bindings"]["proxyPort"])'
```

For the example above, expect `running 127.0.0.1 3128`.

## 6. Read the events

Conduit writes one JSON event per line to `~/Library/Application Support/Conduit/events.ndjson` (the older half in `events.ndjson.1`). Each line has `timestamp` (Unix seconds), `kind`, `event` and `detail`. The [event catalogue](events.md) lists every name.

```sh
tail -n 50 "$HOME/Library/Application Support/Conduit/events.ndjson" | grep -E '"event": ?"(auth|upstream|lifecycle)\.'
```

These events can explain a failed check.

| Event | Meaning |
| --- | --- |
| `auth.kerberos_failed` | Read the reason and check the user's ticket and network connection. |
| `auth.proxy_identity_rejected` | Conduit closed the connection after an invalid proxy proof. Check the configured proxy name with the network administrator. |
| `auth.credentials_unavailable` | The saved NTLM credentials were absent or could not be read. Check the reason and the app's Authentication settings. |
| `auth.sign_in_required` | The proxy asked for credentials while the sign-in mode was **None**. |
| `upstream.tunnel_failed`, `upstream.exchange_failed` | The organization's proxy refused or did not answer. Check `host` and `port`. |
| `lifecycle.module_settled` with `module=proxy` and an outcome other than `started` | The proxy did not start, for example because another program holds `localPort`. Repeat step 2. |

The human-readable log is `~/Library/Logs/Conduit/proxy.log`. The setup window's own `setup.*` events are not in `events.ndjson`; they appear in the app's **Events** view and as `Setup:` lines in `proxy.log`.

## Headless check without the app

From a source checkout, this checks startup with fresh state, ephemeral ports and no upstream. It exits after readiness and leaves the Mac's proxy settings, DNS settings and shell files alone.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcrun swift build --product pm-proxy
bin="$(xcrun swift build --show-bin-path)"
dir="$(mktemp -d /tmp/pm-XXXXXX)"
"$bin/pm-proxy" --minimal --state-dir "$dir" --port 0 --dns-port 0 \
  --exit-after-ready >"$dir/status.ndjson" 2>"$dir/proxy.log"
cat "$dir/ready.json"
```

Keep the directory path short for the control socket. `ready.json` reports the ports that were bound during startup. This check does not exercise the user's upstream. For a running listener, follow the [headless guide](getting-started.md#run-a-headless-proxy). Point `pmctl` at the temporary directory used by `pm-proxy`. The installed app does not expose that control socket.

## Roll back

1. Ask the user to turn the proxy off and quit Conduit from its menu. Conduit restores the macOS proxy and DNS settings it changed.
2. Restore the previous `config.json`, if you kept a copy, or delete it to return to the setup window at the next launch.
3. Start the previous local proxy again, the way it was started before.
4. To remove Conduit, drag it from Applications to the Trash. If the user installed the privileged helper, remove it first, as in [The privileged helper](#the-privileged-helper). Settings stay in `~/Library/Application Support/Conduit`.
