# Deploying trusted networks with MDM

An administrator can set the networks whose own DNS servers Conduit may ask for the proxies' and the PAC file's names when no VPN is connected (decision [0058](../decisions/0058-trust-a-named-network-for-the-proxies-names.md)). Conduit reads them from the managed preferences of `io.github.srps.Conduit`. Only values a profile forces count.

## Keys

| Key | Type | Meaning |
| --- | --- | --- |
| `TrustedNetworks` | Array of dictionaries, at most 16 | The organization's trusted networks. They come before the user's own and are shown read-only in Settings > DNS. |
| `TrustedNetworks[].Name` | String | Shown in Settings and in events. Required. |
| `TrustedNetworks[].DNSServers` | Array of strings, 1 to 4 | The DNS servers the network reports, as IP literals. Every server the network reports must be listed. Required. |
| `TrustedNetworks[].Domains` | Array of strings, 0 to 8 | The network's DNS domain or search domains. When present, the network must report one of them. `*.corp.example` matches any name under `corp.example`. Optional. |
| `TrustedNetworks[].Enabled` | Boolean | Default `true`. |
| `TrustedNetworks[].HTTPSProbe` | Dictionary | Optional. When present, the network is trusted only once a direct TLS handshake with this server presents a leaf certificate whose SHA-256 is one of the pins. |
| `TrustedNetworks[].HTTPSProbe.Host` | String | A host name, resolved through the network's own DNS servers, or an IP literal. Required. |
| `TrustedNetworks[].HTTPSProbe.Port` | Integer | Default `443`. |
| `TrustedNetworks[].HTTPSProbe.CertificateSHA256` | String or array of strings, 1 to 4 | The SHA-256 of the leaf certificate's DER, as 64 hex digits. Colons, spaces and upper case are accepted. Required. |
| `AllowUserTrustedNetworks` | Boolean | Default `true`. When `false`, the user's own entries are ignored, Settings cannot add them, and Conduit never offers to trust a network. |
| `ImportCiscoTrustedNetworks` | Boolean | When set, overrides the user's setting to import Cisco Secure Client's trusted network detection settings. When absent, the user decides (default on). |
| `TrustedNetworkDNSFirstAfterWake` | Boolean | When set, overrides the user's setting. When `true`, for 30 seconds after the Mac wakes or changes network, on a trusted network with no VPN connected, public names are asked of the network's own DNS server first, unencrypted, and of encrypted DNS only when it does not answer. When absent, the user decides (default off). |

An entry that breaks a rule is dropped, not fatal. An `HTTPSProbe` that is not a dictionary, has no `Host` or has no valid pin drops its entry. The `config.managed_trusted_networks` event reports how many entries were kept and dropped. The probe's outcome is reported by `network.trust_probe`.

To find a server's pin, run on a Mac on that network:

```sh
openssl s_client -connect tnd.corp.example:443 -servername tnd.corp.example </dev/null 2>/dev/null \
  | openssl x509 -outform DER | shasum -a 256
```

## Cisco Secure Client

When the import is on, Conduit reads the trusted network detection settings (`TrustedDNSDomains`, `TrustedDNSServers`, `TrustedHttpsServerList`) of each VPN profile in `/opt/cisco/secureclient/vpn/profile/` and `/opt/cisco/anyconnect/profile/`, at most 8 files of at most 1 MiB. Each profile becomes one read-only entry, "From Cisco Secure Client (<file name>)", after the profile's entries and before the user's. As in Cisco Secure Client, when a profile sets both domains and servers, the network must match both. A profile with a `TrustedHttpsServer` and a `CertificateHash` is trusted once that server presents the pinned certificate. A profile without one is never trusted on its own: it only adds "Cisco Secure Client marks this network as trusted" to the prompt below.

## Deploying

1. Find the network's fingerprint on a Mac on that network: `scripts/probe-network.sh` prints it as `Network fingerprint: servers ...; domains ...`.
2. Edit [`io.github.srps.Conduit.mobileconfig`](io.github.srps.Conduit.mobileconfig): replace the sample servers and domains, and the two `PayloadUUID` values with new UUIDs (`uuidgen`).
3. Upload it to your MDM as a custom configuration profile, or in Jamf Pro use Application & Custom Settings > External Applications with the preference domain `io.github.srps.Conduit` and the schema [`conduit-jamf-schema.json`](conduit-jamf-schema.json).
4. Check on a Mac: `defaults read "/Library/Managed Preferences/io.github.srps.Conduit"` shows the keys, and Settings > DNS > Trusted Networks lists the entries as "Managed by your organization".

Conduit reads the profile when its network observer starts and with each network change.

## The trust prompt

When the user entries are allowed and no entry trusts the current network, Conduit refuses the proxies' names there. The first refusal on a network sends one test query for that name to the network's DNS server. The answer is discarded. If the server knows the name, the menu bar popover and Overview ask "This network's DNS knows your proxies. Trust it?" with Review…, Trust, Not now and Never for this network. A notification asks the same with Review… and Never for this network. It cannot trust: Review… and a click on the notification open a review window that shows the network's DNS servers and domains and the risk of trusting it without a certificate pin, and only its Trust button trusts. Never is kept in a list of at most 16 networks, which Settings > DNS can forget. Set `AllowUserTrustedNetworks` to `false` to turn the prompt off.

## Risk

A network that copies the listed DNS servers and domains is trusted too, unless the entry has an `HTTPSProbe`: such a network would also need the pinned server's private key. On a trusted network, an NTLM response or Basic credentials can reach whatever address that network's DNS answers for the proxies. Kerberos is not exposed. List only the organization's own networks, with their domains.
