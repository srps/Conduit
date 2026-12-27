# Quick start

This guide takes you from download to a working proxy in a few minutes. You need an Apple Silicon Mac with macOS 26 or later, and the address of your organization's proxy, for example `proxy.example.com` on port `8080`.

If you build Conduit from source, see [Getting started](getting-started.md) instead. If you are an agent or a script, see [Agent setup](agent-setup.md).

## 1. Install

With Homebrew, run `brew install --cask srps/tap/conduit` and go to step 2.

For a manual install, download the arm64 `.dmg` from [Releases](https://github.com/srps/Conduit/releases/latest). You can [check the download](#verify-a-download) before opening it. Then open the disk image and drag **Conduit** into **Applications**.

### Verify a download

If you want to check the disk image before opening it, download the `.sha256` file from the same release. Put both files in Downloads. In Terminal, replace `<version>` with the release number without the leading `v`.

```sh
cd "$HOME/Downloads"
base='Conduit-<version>-macOS26-arm64'
test -f "$base.dmg" && shasum -a 256 --check --ignore-missing "$base.sha256"
```

Look for `OK` next to the exact disk image name. The checksum file lists both the ZIP and the disk image. The command skips the ZIP if you only downloaded the image.

## 2. Open Conduit the first time

1. Open **Conduit** from Applications.
2. If macOS says it cannot verify the app, click **Done**. Then open **System Settings > Privacy & Security**, scroll down, and click **Open Anyway** next to the Conduit message. Enter your password if macOS asks.

Conduit's releases are signed but not notarized, so macOS asks once. [Release signing](release-signing.md) explains why.

## 3. Follow the setup

On first launch, Conduit opens **Set Up Conduit** if it has no enabled upstream and no PAC URL. To open it again later, click the Conduit icon in the menu bar and choose **Set Up Conduit…**.

1. **Start.** Choose **Import a Configuration File…** if a colleague gave you a Conduit file, or **Set Up Manually**.
2. **Your organization's proxy.** Enter the proxy's host and port. A local proxy helper usually lists it as its parent or upstream proxy in its configuration file. If your organization gives you a PAC file instead, choose **PAC file** and enter its address.
3. **Sign-in.** Choose how the proxy checks who you are:
   - **Kerberos (recommended).** Conduit uses the ticket you get when you sign in to your organization's network. The screen says whether this Mac has one. If it has none, connect to your organization's network or VPN, or run `kinit you@EXAMPLE.COM` in Terminal.
   - **NTLM.** Enter your user name, domain and password. Conduit saves only the password's hash, in your login keychain.
   - **None.** Only if your proxy does not ask you to sign in. Conduit then sends no credentials. If the proxy asks anyway, apps get its `407` answer, and Events shows `auth.sign_in_required`.
4. **Local port.** Apps connect to Conduit at `127.0.0.1` on this port, `3128` by default. If another program already uses the port, the screen names it. See [Switching from another local proxy](#switching-from-another-local-proxy-on-port-3128).
5. **Test.** Conduit saves your settings, starts its proxy and loads a web page through it. If the test fails, the screen says which part failed and what to try. **Open Events** shows the details. You can continue anyway, for example when you are not on your organization's network yet.
6. **Options.**
   - **Launch at login** is on.
   - **Point macOS at Conduit** sets the Mac's proxy settings to Conduit. It needs Conduit's privileged helper, which asks for an administrator password once. Leave it off if your apps already use `127.0.0.1:3128`.
   - **Set proxy variables for Terminal** sets `HTTP_PROXY`, `HTTPS_PROXY` and `NO_PROXY` for new Terminal windows.
7. **Summary.** Click **Done**. Conduit stays in the menu bar.

## 4. Check that it works

- The Conduit icon in the menu bar shows that the proxy is running. Click it to see which proxy serves your traffic.
- In Terminal, run:

  ```sh
  curl --noproxy '' -sS -o /dev/null -w '%{http_code}\n' -x http://127.0.0.1:3128 https://example.com/
  ```

  It prints `200` when the page loaded through Conduit. If you chose another port in the setup, use that port instead of `3128`.

## Do you need the privileged helper?

If your apps already use `127.0.0.1:3128`, Conduit can serve that address without a helper.

The helper is a small system service for these network settings.

- **Manage macOS proxy settings** (**Point macOS at Conduit** in the setup).
- **Manage system DNS**, including the port 53 relay and taking over the VPN's DNS.
- **Manage /etc/resolver split DNS**.
- **DNS Intercept + Transparent Proxy**, and names for tunnels.

Open **Settings > General** and click **Install Helper**. macOS asks for an administrator password. If the helper is outdated, choose **Update Helper**. If it refuses the new app, choose **Reinstall Helper**. To remove it, click **Uninstall Helper** in the same place. See [release installation](release-installation.md#privileged-helper) for compatibility and recovery.

## Switching from another local proxy on port 3128

Only one program can listen on a port. If your current proxy helper uses `127.0.0.1:3128`, the setup shows **Port 3128 is in use by** and the program's name. Conduit never stops another program. You choose:

- **Replace the old proxy.** Keep your apps on `127.0.0.1:3128`.
  1. Note how the old proxy starts, so you can go back. It may be a login item, a Homebrew service (`brew services list`) or a LaunchAgent in `~/Library/LaunchAgents`.
  2. Stop it, and stop it from starting at login. For a Homebrew service, run `brew services stop <name>`. For a LaunchAgent, run `launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/<file>.plist`.
  3. In the setup, click **Check Again**. When the port is free, continue.
- **Try Conduit next to the old proxy.** Click **Use Port 3129** (or the port the setup suggests). Your apps keep using the old proxy. Point one app, or one `curl -x`, at the new port to try Conduit.

To check which program holds the port, run:

```sh
lsof -nP -iTCP:3128 -sTCP:LISTEN
```

Things to check after the switch:

- Apps that had the old proxy's address still work, because Conduit now serves the same address.
- If your old helper had a list of hosts that bypass the proxy, add them in Conduit under **Settings > Upstreams & Routing**.

To go back:

1. Click the Conduit icon and turn the proxy off, then choose **Quit Conduit**. Conduit restores the macOS proxy settings it changed.
2. Start the old proxy again the way you stopped it, for example `brew services start <name>`.
3. To keep Conduit from starting at login, turn off **Launch at login** in Conduit's settings under **General** first, or remove it in **System Settings > General > Login Items**.
