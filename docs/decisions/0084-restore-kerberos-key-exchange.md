# 0084: Restore Kerberos key exchange and keep proxy proof checks

- Date: 2026-12-31
- Decision: accepted (owner, 2027-01-01, #600)
- Implementation: implemented
- Validation: pending
- Supersedes: 0066
- Superseded by: none

## Context

[0066](0066-verify-the-proxys-kerberos-proof.md) set `ap-req-dh-groups` to `NONE` in the app to reduce the allocation Apple Heimdal retains per handshake (FB26136647). The owner asked to restore forward secrecy now that [0083](0083-retire-kerberos-workers.md) reclaims those allocations by retiring the worker.

## Decision

Leave key exchange to macOS. Ship no `com.apple.Kerberos.plist` in the app. Apple's [GSS initiator](https://github.com/apple-oss-distributions/Heimdal/blob/Heimdal-710.0.1/lib/gssapi/krb5/init_sec_context.c#L1608-L1618) sets up forward secrecy (PFS) for mutual authentication. [Heimdal](https://github.com/apple-oss-distributions/Heimdal/blob/Heimdal-710.0.1/lib/krb5/pfs.c#L131-L136) defaults to `ALL` when no groups are configured. System policy and the peer determine the result.

Keep requesting mutual authentication. Reject an invalid proof before opening a tunnel or releasing an HTTP response. Accept a missing proof for compatibility and report it if this proxy proved its identity earlier in this run.

## Alternatives

Keeping `NONE` saves about 768 KiB per full worker at the measured rate and prevents PFS. Forcing a group list in the bundle would override the platform's choice again.

## Consequences

At 224 bytes per ordinary start, the observed allocation reaches about 896 KiB per 4,096 starts. A worker can overlap its replacement until its last context completes. These figures exclude the rest of the process footprint. The exchange concerns Kerberos session keys. It leaves the client's TLS settings unchanged.

## Invariants and verification

The app and its worker must see the same system policy. A bundled override, a wrong proof reaching the client or a proof lost at rotation would violate this decision. A verified proof alone does not demonstrate that the peer accepted PFS.

## Implementation evidence

[Packaging](../../bundle-app.sh) omits the override. [Bundle tests](../../scripts/test-dev-bundle.sh) check production, dev, shared and published bundles with a stale file in the source resources. They also rebuild a release over an older app containing the file. [Proof tests](../../Tests/ConduitTests/ProxyIdentityVerificationTests.swift) cover HTTP and CONNECT. [The rotation scenario](../../Sources/pm-sim/KerberosWorkerScenarios.swift) checks an outstanding proof across worker replacement.

On 2026-12-31 an ad-hoc-signed release rebuilt over the old plist and a separate build extracted from the release ZIP both passed signature verification and contained no override.

On arm64 macOS 27.3.1, two isolated test bundles ran the same executable with synthetic inputs and outbound IP connections blocked. Both used normal Kerberos configuration loading and requested PFS from the system Heimdal authenticator builder. Each ran four consecutive workers with 4,096 calls per worker. With the old plist, workers read `NONE` and produced 186–188 byte authenticators. With the release resources, workers read no override and produced 360–362 byte authenticators. After 32 warm-up calls per worker, the median allocation retained per call rose from 32 to 224 bytes. Each retired process exited.

Does not prove: negotiation with a corporate proxy. Check managed SSO, peer acceptance of the exchange and proof verification across rotation on the VPN.

## Open questions

Which deployed proxies accept the optional exchange?
