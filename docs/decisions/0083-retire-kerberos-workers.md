# 0083: Retire Kerberos workers to reclaim Heimdal allocations

- Date: 2026-12-31
- Decision: accepted (owner, 2027-01-01, #600)
- Implementation: implemented
- Validation: pending
- Supersedes: none
- Superseded by: none

## Context

[0066](0066-verify-the-proxys-kerberos-proof.md) records the Apple Heimdal leak reported as FB26136647. Disabling the optional key exchange in the app bundle reduces the lost allocation. Even after Conduit releases its own buffers and GSS context, the smaller allocation still accumulates for the lifetime of the process. The proxy needs to stay available throughout the working day.

## Decision

Keep the mutual authentication and proof policy from 0066. In the app and daemon, start another copy of the signed executable on the first Kerberos handshake. Use the system GSS framework there. On the next start after 4,096 attempts, switch to a fresh worker. Count each initial attempt, including failures, bare re-challenges and the single retry after KDC recovery. Keep continuations and proofs with their original contexts. Once its last context is released, a retired worker exits and macOS reclaims its memory.

Keep one current worker and at most one draining worker per factory. Allow at most 1,024 outstanding contexts per worker, counting queued discards. If starting would exceed either limit, return a capacity failure. The parent still controls the initiator gate, ticket recovery, fallback policy and structured events. The one-shot KDC recovery process remains separate. Dev hosts keep their injected providers. Headless tools keep in-process GSS.

## Alternatives

- Restarting the runtime would interrupt established tunnels and the local proxy.
- Disabling mutual authentication would give up the proof check and leave the smaller leak.
- Shipping a different Heimdal would require a separate integration with the login session's managed SSO credentials. The system GSS interface exposes no handle to the lost allocation.

## Consequences

The worker adds a process, two local socket pairs and a launch cost on the first attempt and at rotation. The measured 32 or 224 bytes per ordinary start correspond to about 128 or 896 KiB per 4,096 starts. These figures describe the observed allocation alone. Process footprint also includes the runtime, GSS state, diagnostics and outstanding contexts. The draining worker can overlap the new one.

The [threat model](../threat-model.md) describes the peer checks and token boundary. Each exchange has a 15-second I/O deadline. A worker stuck inside a native call exits after 17 seconds. A lost worker fails the affected handshakes. That includes one slow ticket lookup: at 15 seconds it takes down every other handshake still waiting on the same worker, and the KDC recovery of #99 does not run for it, because a timeout says nothing about the KDC. A later fresh handshake can replace it. A worker fault never permits a switch to NTLM. [0084](0084-restore-kerberos-key-exchange.md) removes the bundle override. Once a macOS fix is verified across supported versions, the worker can be removed independently.

## Invariants and verification

No GSS context or key moves between processes. A presented proof must verify before the proxy releases an HTTP response or opens a tunnel. A missing proof follows 0066 and releases the context at handshake completion. No established tunnel depends on its worker staying alive. Unbounded worker growth, an unreaped retired worker or an accepted incorrect proof would disprove this design.

## Implementation evidence

[The pool](../../Sources/ProxyAuth/KerberosWorkerPool.swift) assigns handshakes and bounds outstanding work. [The worker](../../Sources/ProxyAuth/KerberosHandshakeWorker.swift) owns the contexts. [PlatformMac](../../Sources/PlatformMac/KerberosWorker.swift) launches the executable, checks both peers and transports bounded frames. [Worker tests](../../Tests/ConduitTests/KerberosWorkerTests.swift) cover rotation, recovery, cancellation and backpressure. [Transport tests](../../Tests/ConduitTests/KerberosWorkerTransportTests.swift) cover bad frames and timeouts. [HTTP and CONNECT tests](../../Tests/ConduitTests/ProxyIdentityVerificationTests.swift) check the proof policy. [The rotation scenario](../../Sources/pm-sim/KerberosWorkerScenarios.swift) uses real child processes and synthetic tokens and observes the old process exit.

On 2026-12-31 an offline arm64 macOS 27.3.1 experiment used synthetic inputs with the system Heimdal authenticator builder through the worker transport. Four workers per setting ran 4,096 calls each. After 32 warm-up calls per worker, the median increase in allocated bytes per call was 32 without the optional exchange and 224 with it. All retired workers exited. The standalone experiment used no corporate tickets or proxy connections.

An accelerated run of 256 workers with 64 calls apiece observed five open parent descriptors at each measurement and all 255 retired children gone. Running the same experiment under `leaks --atExit` reported zero leaked bytes in the parent test process. The rotation scenario also passed in a temporary ad-hoc-signed simulator bundle with the hardened runtime enabled.

[The off-pool queues](../../Sources/ProxyKernel/Proxy/AuthCredentialRetry.swift) have 48 slots each for token calls and proofs. macOS runs at most 64 blocked queue threads in a process, so 64 token calls left no thread for a proof. [Queue tests](../../Tests/ConduitTests/AuthCredentialRetryTests.swift) check that saturation of the former leaves the latter usable. With synthetic providers blocked simultaneously on both lanes, the parent rejected the unverified response at 15 seconds, a replacement answered a fresh handshake, and the stalled process exited at 17 seconds.

On 2027-01-01 an installed build used the login session's SSO credentials on a corporate VPN. Two proxies proved their identity through the worker. At one reading, 181 sign-ins had left 181 allocations of 224 bytes, all in the worker. In about 10 hours of that Mac's logs, mostly from builds without the worker, the slowest of 20,733 successful sign-ins had its token after 4.6 seconds. A lookup that hung or failed is not in that count. A simulator run with synthetic tokens took 13,440 handshakes, 48 at a time, through three rotations at the shipped limit without a failure and with at most two workers alive.

The 15-second limit was tested on 2027-01-01 on macOS 27.3.1, with a made-up realm in a container and a KDC on loopback that accepts requests and never answers. One proxy ticket lookup took 133 seconds to fail. Lookups run one at a time, so without a limit every new sign-in waits behind it, also to a proxy whose ticket is cached: in-process, one was still waiting at 75 seconds. Through the worker the lookup ended at 15 seconds, a fresh worker took over, and all 109 sign-ins to the other proxy succeeded in 42 seconds, two of them after a 15-second wait. One sign-in whose proof had been left open from before the lookup failed, as described above. A proof normally follows its token by milliseconds, and no new token is made during the lookup, so few can be open when the limit is reached. With one silent KDC and one that answers, a ticket took 1 second.

Does not prove: real proxy authentication across rotation, or the combined footprint of an installed app and its workers over a day. Check both before treating validation as passed.

## Open questions

Which macOS release fixes FB26136647, and when can Conduit drop the workaround?
