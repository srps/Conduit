# Deploying trusted networks with MDM

An administrator can set the networks whose own DNS servers Conduit may ask for the proxies' and the PAC file's names when no VPN is connected (decision [0058](../decisions/0058-trust-a-named-network-for-the-proxies-names.md)). Conduit reads them from the managed preferences of `io.github.srps.Conduit`. Only values a profile forces count.

## Keys

| Key | Type | Meaning |
| --- | --- | --- |
| `TrustedNetworks` | Array of dictionaries, at most 16 | The organization's trusted networks. They come before the user's own and are shown read-only in Settings > DNS. |
| `TrustedNetworks[].Name` | String | Shown in Settings and in events. Required. |
| `TrustedNetworks[].DNSServers` | Array of strings, 1 to 4 | The DNS servers the network reports, as IP literals. Every server the network reports must be listed. Required. |
| `TrustedNetworks[].Domains` | Array of strings, 0 to 8 | The network's DNS domain or search domains. When present, the network must report one of them. Optional. |
| `TrustedNetworks[].Enabled` | Boolean | Default `true`. |
| `AllowUserTrustedNetworks` | Boolean | Default `true`. When `false`, the user's own entries are ignored and Settings cannot add them. |

An entry that breaks a rule is dropped, not fatal. The `config.managed_trusted_networks` event reports how many entries were kept and dropped.

## Deploying

1. Find the network's fingerprint on a Mac on that network: `scripts/probe-network.sh` prints it as `Network fingerprint: servers ...; domains ...`.
2. Edit [`io.github.srps.Conduit.mobileconfig`](io.github.srps.Conduit.mobileconfig): replace the sample servers and domains, and the two `PayloadUUID` values with new UUIDs (`uuidgen`).
3. Upload it to your MDM as a custom configuration profile, or in Jamf Pro use Application & Custom Settings > External Applications with the preference domain `io.github.srps.Conduit` and the schema [`conduit-jamf-schema.json`](conduit-jamf-schema.json).
4. Check on a Mac: `defaults read "/Library/Managed Preferences/io.github.srps.Conduit"` shows the keys, and Settings > DNS > Trusted Networks lists the entries as "Managed by your organization".

Conduit reads the profile when its network observer starts and with each network change.

## Risk

A network that copies the listed DNS servers and domains is trusted too. On a trusted network, an NTLM response or Basic credentials can reach whatever address that network's DNS answers for the proxies. Kerberos is not exposed. List only the organization's own networks, with their domains.
