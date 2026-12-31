# Authentication architecture

Conduit authenticates **to the upstream proxy**. For the sign-in choices in **Set Up Conduit**, see the [quick start](quick-start.md#3-follow-the-setup). This page follows a request from the host to the proxy and back.

## Choose a mode

`ProxyConfig.authMode` selects the strategy. A configuration that omits the field defaults to `systemNegotiated`. An explicit choice survives a reload.

| Saved value | Behaviour on a new connection |
| --- | --- |
| `systemNegotiated` | Try Kerberos using the macOS ticket cache. An eligible failure on the initial leg may use saved NTLM credentials. |
| `ntlmv2` | Use NTLMv2 directly. The handshake needs saved credentials. |
| `none` | Send no credentials. If the upstream asks for sign-in, report `auth.sign_in_required` and return the `407` to the client. |

Releases through 0.7.0 cannot read a configuration that uses `none`. Change the mode before downgrading.

## Where the provider comes from

[RuntimeHost](../Sources/ConduitRuntime/RuntimeHost.swift), [pm-proxy](../Sources/pm-proxy/PMProxy.swift) and [pm-tunnel](../Sources/pm-tunnel/PMTunnel.swift) build a provider with [`credentialBasedAuthenticatorProvider`](../Sources/ProxyAuth/AuthenticatorFactory.swift). Each call receives an `UpstreamProxy` and reads the configuration supplied by its host.

For modes that send credentials, the host name and port must match an enabled upstream. Host comparison ignores case. A PAC result alone does not grant permission to send credentials. The factory refuses an unconfigured or disabled destination and emits `auth.upstream_not_trusted`. Mode `none` needs no credential lookup.

The app and daemon use a [credential manager](../Sources/PlatformMac/CredentialManager.swift) over the injected secret store. The shipping app uses the login Keychain. The dev app uses an in-memory store. The two command-line forwarding tools start with empty in-memory providers. They can use a Kerberos ticket but have no access to the app's saved NTLM credentials.

## Connection and challenge handling

The kernel owns the [`ProxyAuthenticator` protocol](../Sources/ProxyKernel/Abstractions/ProxyAuthenticator.swift). An authenticator can hold the state of one handshake. The [HTTP exchange](../Sources/ProxyKernel/Proxy/ConnectionPool.swift) and [CONNECT handshake](../Sources/ProxyKernel/Proxy/CONNECTHandler.swift) use it as follows.

1. An already authenticated pooled connection can carry another request without another initial token. Otherwise, the handler obtains a handshake permit and asks the provider for an authenticator.
2. For a credentialed mode, the handler generates the initial token off the NIO event loop and returns to the loop to write the request. `NoSignInAuthenticator` releases the permit and sends the request without a `Proxy-Authorization` header.
3. On a `407` challenge, the **same authenticator** processes the `Proxy-Authenticate` values. A missing reply token while the upstream still demands authentication means rejection. A second rejection after an NTLM reply can invalidate the cached credential.
4. On acceptance, the handler checks for a proxy identity proof before it releases the HTTP response or opens the tunnel. A successful initial token alone does not establish the proxy's identity.

### KerberosAuthenticator

[KerberosAuthenticator](../Sources/ProxyAuth/KerberosAuth.swift) uses the system GSS provider for the proxy's `HTTP@host` service. It requests mutual authentication and keeps the context for the challenge and final proof. Reset releases the context.

The app and daemon leave Kerberos key exchange to macOS. A compatible peer can negotiate forward secrecy for the Kerberos session key. Verifying a proxy's proof does not establish whether the peer accepted that exchange. [Decision 0084](decisions/0084-restore-kerberos-key-exchange.md) retains the following proof policy.

| Proof in an accepted Kerberos response | Result |
| --- | --- |
| Valid | Continue. Report `auth.proxy_identity_verified` the first time this host proves its identity. |
| Missing | Continue for compatibility. Report `auth.proxy_identity_missing` if this host proved its identity earlier in this run. |
| Invalid | Close the connection and report `auth.proxy_identity_rejected` before any response or tunnel data reaches the client. |

The provider remembers up to 64 proved hosts. Once full, it cannot track a further host's missing proof. It still refuses an invalid proof. NTLM and **None** have no Kerberos proof to check.

### Kerberos handshake worker

The app and daemon start a [copy of their own executable](../Sources/PlatformMac/KerberosWorker.swift) on the first Kerberos request. Apple Heimdal retains an allocation each time it builds an authenticator (FB26136647). The [worker pool](../Sources/ProxyAuth/KerberosWorkerPool.swift) sends new handshakes to a fresh process after 4,096 starts. The old process exits when the last outstanding handshake finishes. This releases its allocations without interrupting established connections. [Decision 0083](decisions/0083-retire-kerberos-workers.md) records the limits and the installed check still due.

The parent serializes ticket requests across workers and owns the retry policy. Ticket priming for KDC recovery uses a separate one-shot process. Each challenge and final proof goes to the process holding that handshake's context. A lost context fails the handshake. A fresh request can start a replacement worker. Dev hosts use the injected provider and headless tools keep their in-process provider.

### NegotiateAuthenticator

The composite authenticator tries Kerberos first. It can defer fallback while the kernel retries a transient credential failure. When the failure permits fallback, the authenticator asks for NTLM credentials and keeps the selected strategy for the rest of the handshake. A challenge error or rejected proof does not start a new NTLM handshake.

`auth.kerberos_succeeded` means GSS produced the initial token. `auth.kerberos_fallback_ntlm` records a switch to NTLM. `auth.kerberos_failed` records a failure that reached the request without an NTLM answer. Repeated events can be rate-limited. See the [event catalogue](events.md) for reasons and recovery events.

### NTLMAuthenticator

[NTLMAuthenticator](../Sources/ProxyAuth/NTLMAuth.swift) sends the initial negotiate message, reads the proxy's challenge and produces the authenticate message. The credential manager keys the saved entry by `domain|username|profileName`. [ProxyCredentials](../Sources/ProxyKernel/Security/ProxyCredentials.swift) carries the NT hash in `SecretBytes`. Keep passwords, hashes and authorization headers out of configuration, events and logs.

[Proxy start](../Sources/ConduitRuntime/RuntimeHostLifecycle.swift) warms the credential cache in the background unless the mode is `none`. This is separate from the authenticator's on-demand fallback. A failed store read can produce `auth.credentials_unavailable`. When a rejected NTLM reply causes eviction, `auth.credentials_dropped` refers to the in-memory cache. The saved Keychain item remains.

## Verification

[ProxyIdentityVerificationTests](../Tests/ConduitTests/ProxyIdentityVerificationTests.swift) exercises both HTTP and CONNECT. [NoSignInModeTests](../Tests/ConduitTests/NoSignInModeTests.swift) and [NTLMCredentialCacheTests](../Tests/ConduitTests/NTLMCredentialCacheTests.swift) cover the other modes. For focused simulator checks, run the following from the repository root.

```sh
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
xcrun swift run pm-sim kerberos-proxy-identity
xcrun swift run pm-sim kerberos-worker-rotation
xcrun swift run pm-sim kerberos-fallback-flood
xcrun swift run pm-sim ntlm-credential-cache
xcrun swift run pm-sim auth-none-407
```
