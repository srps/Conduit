# Getting started from source

To install a release, follow the [quick start](quick-start.md). The steps below let you try Conduit from a checkout while the installed app keeps serving your Mac.

## Build from source

Use an Apple Silicon Mac with macOS 26 or later and full Xcode. The package uses Swift tools 6.4 and CI runs Xcode 27.2. Point `DEVELOPER_DIR` at your Xcode installation in each Terminal window. The standalone Command Line Tools lack XCTest.

```sh
git clone https://github.com/srps/Conduit.git
cd Conduit
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcrun swift build --product pm-proxy
xcrun swift build --product pmctl
bin="$(xcrun swift build --show-bin-path)"
```

## Run a headless proxy

This starts a direct-only proxy and DNS forwarder on free loopback ports. It leaves the Mac's proxy settings, DNS settings, resolver files and login items alone. Use a fresh, short path so the control socket fits.

```sh
state="$(mktemp -d /tmp/pm-XXXXXX)"
printf 'State directory %s\n' "$state"
"$bin/pm-proxy" --minimal --state-dir "$state" --port 0 --dns-port 0 --status-interval 2
```

Leave the process running. Standard output contains newline-delimited JSON, starting with a `ready` record. With `--status-interval 2`, changed status is reported at most once every two seconds. Logs go to standard error. Add `--socks-port 0` if you also want a SOCKS5 listener.

In another Terminal window in the same checkout, substitute the printed directory below. The ready file records which ports the operating system assigned. `pmctl status` asks the running instance for its current state.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
state='/tmp/pm-XXXXXX'
bin="$(xcrun swift build --show-bin-path)"
"$bin/pmctl" status --state-dir "$state"
port="$(plutil -extract proxyPort raw -o - "$state/ready.json")"
curl --noproxy '' -I -x "http://127.0.0.1:$port" https://example.com/
```

The last command makes an external request. Skip it on an isolated network. Press **Control-C** in the first window to stop the test process. For a startup check that exits on its own, see [agent setup](agent-setup.md#headless-check-without-the-app).

### Configure an upstream proxy

After stopping the test process, save the following as `config.json` in the same temporary directory. Replace the example host and port with your proxy's address.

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

Start it again in the first window, omitting `--minimal` so Conduit reads the file. The command-line ports override the configured listener ports for this run. Read the new `ready.json` before trying another request.

```sh
"$bin/pm-proxy" --state-dir "$state" --port 0 --dns-port 0 --status-interval 2
```

`systemNegotiated` can use your macOS Kerberos ticket. Check it with `klist`. The headless tool starts with an empty in-memory credential store and cannot use the app's saved NTLM credentials. To try NTLMv2 or password fallback, use the [installed app](quick-start.md#3-follow-the-setup). Mode `none` sends no credentials and returns a proxy's `407` challenge to the client. See [configuration fields](agent-setup.md#3-write-the-configuration).

## Try the menu bar app

Build a separate dev bundle and launch a new instance.

```sh
./bundle-app.sh --dev
open -n -a "$PWD/Conduit Dev.app" --args --section dns
```

**Conduit Dev** uses scratch state and fake machine services for proxy settings, the helper and Keychain. Notifications, network-path monitoring and wake observation still use macOS. Use synthetic settings. See [trying a change in the app](../CONTRIBUTING.md#try-a-change-in-the-app) for more options.

## Run the DNS forwarder on its own

```sh
xcrun swift run pm-dns --minimal --port 0 --verbose
```

Read the port in the `pm-dns running on` message. In a second window, substitute that number for `<port>` below. Only this query goes to the test listener. Keep your system DNS settings unchanged.

```sh
port='<port>'
dig @127.0.0.1 -p "$port" example.com
```

Stop the forwarder with **Control-C**.

## Next steps

- [Build the app and run tests](../CONTRIBUTING.md) with the same toolchain as CI.
- [Explore the architecture](architecture.md) and [engineering guidelines](STYLE.md).
- [Review the roadmap](../ROADMAP.md) before planning a change.
