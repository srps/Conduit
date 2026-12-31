# 0066: Verify the proxy's Kerberos proof, and turn off the key exchange that leaks

- Date: 2026-12-26
- Decision: superseded (owner, 2026-12-26, #422)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: 0084

## Context

Conduit asks for Kerberos mutual authentication (`GSS_C_MUTUAL_FLAG`). The proxy answers with a proof in the `Proxy-Authenticate` header of the response that accepts the handshake. Conduit never read it, so a proxy that could not prove its identity was used all the same.

The flag also has a cost. On macOS 27.3 an installed 0.8.0, 14 hours after launch, held 75,405 leaked blocks of 224 bytes, 16.9 MB of a 78 MB footprint. Heimdal's `_krb5_build_authenticator` encodes extra data into a buffer, copies it into the authenticator and never frees the buffer. It does so once per handshake, whether or not the handshake completes, and returns no pointer to it. Mutual authentication makes the buffer larger, because Heimdal then adds a Diffie-Hellman exchange (PFS) for the session key.

The owner asked for the leak to be fixed without giving up mutual authentication, and for the proof to be checked.

## Decision

- Check the proof before a tunnel opens or a response reaches the client. A wrong proof closes the connection and emits `auth.proxy_identity_rejected`.
- A response without a proof is accepted. When that proxy has proved itself since the runtime started, `auth.proxy_identity_missing` reports it. The owner chose to warn only, for now.
- The app bundle carries `com.apple.Kerberos.plist` with `ap-req-dh-groups` set to `NONE`. Heimdal reads that name from the main bundle's Resources, so the setting reaches only this process.

## Alternatives

- Drop `GSS_C_MUTUAL_FLAG`: the same reduction of the leak, without the proof.
- Refuse a missing proof from a proxy that has sent one before: stops an impostor that leaves the proof out, but cuts the user off if a genuine proxy sometimes omits it.
- Require a proof from every proxy: breaks a proxy that asks for no sign-in, or one that does not support it.
- Set `KRB5_CONFIG`: replaces macOS's list of configuration files and is inherited by child processes.
- Make tokens in a process that is replaced now and then: removes the rest of the leak, for about 4 MB of permanent footprint.

## Consequences

The leak falls from 224 bytes per handshake to 32 in `pm-proxy` and 48 in a standalone probe. The check costs one hop off the event loop and typically 0.1 to 0.4 ms per authenticated connection, against about 5 ms for the token.

Without PFS, someone who later obtains the proxy's long-term key could recover the session keys of recorded handshakes. Conduit signs in with Kerberos and encrypts nothing with those keys.

A plain HTTP request has already been sent when its response is checked; only the response is withheld. An impostor that omits the proof is reported, not refused.

The remaining leak was reported to Apple on 2026-12-26 as FB26136647, with a reproducer. In the published Heimdal source, `_krb5_build_authenticator` (`lib/krb5/build_auth.c`) reuses `buf` for the second encoding without freeing the first. SPNEGO and the Kerberos mechanism both leak. Once a macOS release fixes it, `com.apple.Kerberos.plist` is no longer needed on that release, and removing it brings PFS back.

## Invariants and verification

No byte from a proxy whose proof is wrong reaches a client. A genuine proxy refused with `auth.proxy_identity_rejected` disproves the design.

## Implementation evidence

[`KerberosAuth.swift`](../../Sources/ProxyAuth/KerberosAuth.swift) checks the proof, [`CONNECTHandler.swift`](../../Sources/ProxyKernel/Proxy/CONNECTHandler.swift) and [`ConnectionPool.swift`](../../Sources/ProxyKernel/Proxy/ConnectionPool.swift) hold the response back for it. [`ProxyIdentityVerificationTests.swift`](../../Tests/ConduitTests/ProxyIdentityVerificationTests.swift) covers right, wrong and missing proofs on both paths, and `pm-sim kerberos-proxy-identity` the runtime.

On 2026-12-26, over a VPN, this build opened 15 tunnels through each of three corporate proxies. The two that require a sign-in sent a proof that verified, and a copy of it with one byte changed was refused. The third sends no proof and was used. The leak per tunnel was 32 bytes with the bundled setting and 224 without it, and the time to a finished TLS handshake was the same.

On 2026-12-31 [0084](0084-restore-kerberos-key-exchange.md) kept the proof policy and removed the bundle override after [0083](0083-retire-kerberos-workers.md) moved the allocation into replaceable workers.

Does not prove: the leak rate of an installed build over a day.

## Open questions

None. Refusing a missing proof later takes a new record.
