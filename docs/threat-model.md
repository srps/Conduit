# Conduit Threat Model

Status: baseline for the security-hardening work. Update this file whenever auth, credential storage, PAC evaluation, helper privileges, gateway mode, or tunnel routing changes.

## Scope

Conduit is a local macOS proxy runtime with privileged system-integration helpers. The primary assets are upstream credentials, Kerberos/NTLM tokens, routing decisions, system proxy/DNS state, local listener availability, and the integrity of CONNECT/SNI target mapping.

Trusted boundaries:

- `ProxyKernel` is side-effect-free and owns routing, DNS forwarding, tunnels, and structured events.
- `ProxyAuth` owns NTLM/Kerberos token generation.
- `ProxyPAC` owns CFNetwork PAC evaluation.
- `PlatformMac` owns Keychain, `networksetup`, helper IPC, login items, notifications, and `/etc/resolver`.
- `ConduitHelper` is privileged and accepts only versioned, validated IPC commands.

## Threats

### Malicious PAC

Asset: routing integrity and process availability.

Boundary: PAC text is remote input. It enters through `CFPACEvaluator` and is consumed by `PACRoutingEngine`.

Existing controls: PAC execution uses macOS CFNetwork rather than JavaScriptCore; PAC routing has evaluation timeout behavior, route cache bounds, and a local PAC serving layer that keeps browsers pointed at a stable loopback PAC.

Usable chains retain only the first `pacUsableRouteLimit` PROXY/DIRECT entries
(default 32, validated 1–128), in original order. PACChain constructors enforce
the 128-route ceiling even for alternative adapters; the engine caches chains at
that ceiling and applies the configured lower limit to every answer it hands out.
Excess entries cannot promote DIRECT or bypass strict mode. The 512-key cache
retains at most 512 × 128 routes, whatever the configured limit. Truncation
diagnostics use counts only and one global rate-limit slot per engine, so a PAC
cannot allocate a per-endpoint diagnostic table or log its raw text. Native
evaluation output is still transient input; this bound covers retained chains
and fallback attempts, not CFNetwork's own internal evaluation allocations.

Fetch bounds: HTTPS and regular-file PAC reads enforce the shared 256 KiB ceiling during accumulation; HTTPS rejects unsuccessful status responses and cancels incomplete transfers. Refresh failures retain the previous evaluator. Candidate evaluation checks basic script validity before installation, within the existing evaluation timeout; it cannot validate every script branch.

Current gaps: PAC source authenticity is still inherited from the configured URL and the corporate network. Audit logging of PAC decisions is planned but not shipped.

Planned work: connection audit log, upstream certificate pinning, and `pm-sim pac-fallback`.

### MITM On Upstream Proxy

Asset: target routing, proxy authentication exchange, and user trust in upstream identity.

Boundary: the local runtime connects to configured corporate upstream proxies on the network.

Existing controls: upstream host/port values are validated through `ProxyConfig`; metadata endpoints are blocked across direct and proxied paths; auth headers are now redacted before logs/events.

Current gaps: upstream certificate pinning is not implemented, and most corporate proxy connections are explicit proxy TCP connections rather than a pinned TLS channel.

CONNECT response framing is parsed under a 64 KiB accumulation ceiling using byte offsets. Malformed, signed, overflowing, duplicate, or conflicting body lengths and invalid chunk framing fail the handshake with a structured event. Any 2xx ends HTTP framing at its header boundary. Upstream reads then pause, and bytes the server sent first stay with the handshake handler until the consumer's relay is installed, which then receives them once and in order (`CONNECTCoordinator.attachRelay`). Tunnel bytes do not count against the response ceiling.

Planned work: per-upstream SPKI hash config with mismatch refusal and structured event.

### Keychain Credential Theft

Asset: saved NTLM credential material.

Boundary: `PlatformMac.CredentialManager` and `KeychainStore` are the only Keychain-backed credential providers; headless tools use `InMemoryCredentialProvider`.

Existing controls: plaintext passwords are not persisted; stored NT hash travels through `SecretBytes`; credentials cross module boundaries as `ProxyCredentials`, not arbitrary dictionaries or JSON; `pm-proxy` does not link `PlatformMac`. `CredentialManager` keeps the last credential it read in memory (one entry, as `SecretBytes`) for the life of the process or until a save, clear, proxy start or rejecting 407, rather than reading the Keychain per handshake (#98); a failed read is reported as `auth.credentials_unavailable` with a reason, never the secret.

Current gaps: Keychain ACL tightening is not complete; signed-caller restriction exists for the helper (#46) but not for Keychain items. The current helper installation model is LaunchDaemon-based rather than `SMAppService` signed-helper distribution.

Planned work: Keychain accessibility/caller audit as part of the security-hardening work, and Data Protection Keychain after Developer ID signing.

### In-Memory Token Snooping

Asset: Kerberos, NTLM, bearer, and proxy authorization tokens while live in process memory.

NTLM fixed-width wire fields use unaligned integer loads because `Data` storage
has no integer-alignment contract. Existing header-length and offset validation
still precedes decoding. A regression exercises a deliberately unaligned base
address and verifies security-buffer lengths, offsets and payload extraction.

Boundary: token strings exist briefly in auth handlers and HTTP headers; logs/events are the durable exfiltration risk.

Existing controls: credential hashes use `SecretBytes` with redacted description and zero-on-deinit; `LogSink` and `RuntimeEvent` detail sanitization masks auth/cookie headers, bearer tokens, and long base64-like tokens.

Current gaps: Swift `String` remains unavoidable for one-shot HTTP header values and SwiftUI secure-field input.

Planned work: connection audit log with masked fields only; continue shrinking token lifetime at auth boundaries.

### Kerberos handshake worker

The app and daemon isolate the lifetime of Apple's GSS allocations in a [handshake worker](decisions/0083-retire-kerberos-workers.md). The worker accepts only two inherited Unix socket pairs. It checks both peer audit tokens, its live parent's PID, effective user and code signature before sending a ready frame. The parent checks its child's signature before sending a service name or token. Both require the same code directory hash as their own executable. An update that changes the executable during launch can therefore reject a new worker. The dev app rejects worker entry before dispatch.

The boundary carries service hosts, opaque Kerberos tokens, context IDs and typed outcomes. Context keys remain in the worker. Neither passwords nor NT hashes are sent. Frames travel in `SecretBytes` across modules. Intermediate framework and codec copies may remain in process memory. No named listener, file, command argument or diagnostic carries the tokens. A frame over 256 KiB, a bad response or a lost transport retires the channel. The parent never replays a continuation or accepts a supplied proof after losing its context. Only an eligible Kerberos error can authorize fallback.

### Kerberos KDC Recovery

Apple's published [Heimdal negative-cache implementation](https://github.com/apple-oss-distributions/Heimdal/blob/1635de38a813f6e1dd3f8fd270683187ad4f02be/lib/gssapi/krb5/init_sec_context.c) retains failed service-ticket requests process-wide, without a TTL, until credential-cache/clock notifications. This is a source-backed explanation compatible with #99's restart recovery, not an independently reproduced diagnosis of the corporate incident.

The app and daemon can request the affected ticket in a separate, one-shot copy of the same signed executable. Recovery dispatch precedes runtime composition. It accepts one bounded hostname argument, uses the existing SSO ticket cache, discards the token, and emits canonical JSON status codes only. No password, hash or token crosses this recovery channel. PlatformMac owns process launch behind `KerberosTicketRecovering`. Dev and both host harnesses inject a fake. Headless tools have no worker recovery collaborator.

Recovery runs only for an initial-leg confirmed KDC-unreachable failure, once per minute across the factory, and holds the existing process GSS gate through priming and one retry. The worker command has a 3-second deadline, kept short because queued handshakes wait on the gate from cooperative-pool threads, and 512-byte per-stream output ceiling, plus CommandRunner's bounded termination/drain grace. Worker output is validated and never logged. Failure retains existing NTLM/no-password behavior; continuation/integrity/SPN errors are not retried by this policy. Probe causes are retained for at most the probe interval in a fixed-capacity cache so logging does not generate extra TGS requests; retained codes are labeled `krb5_probe=cached` and cannot trigger recovery.

Residual validation: installed SSO credential-access policy, credential-cache notification delivery and recovery during a real recurrence require owner-run validation. A worker may find an already-cached ticket without generating a cache-change notification, or notification delivery may fail; the parent retry can therefore still fail. Such outcomes emit `auth.kerberos_recovery_failed stage=retry` and keep fallback behavior. This path does not promise to reset arbitrary process-wide framework state, and #99 stays open for that evidence.

### URL Secrets In Observability

Asset: short signed-URL parameters, query credentials, and fragment values supplied by clients.

Boundary: wire request targets enter ordinary logs, structured events, active connection snapshots, audit records, and exported diagnostics.

Controls: HTTP handlers use `SensitiveValueSanitizer.observableTarget` for observation-only messages. Active connection construction and audit targets apply the same policy. Query/fragment suffixes are cut lexically, including malformed URLs, before URL parsing; encoded path delimiters remain intact. Log/event sanitizers also scrub embedded absolute URLs, and diagnostics apply equivalent filtering plus field-specific topology redaction. Routing and forwarding retain the original request inputs.

Limits: this does not redact arbitrary short secrets embedded in path segments, erase old log files, or establish a universal safe-string type. Kernel and control diagnostics remain separate implementations, with parity tests; see the refactor notes. Fragment stripping from forwarded HTTP URLs follows existing HTTP behavior.

Validation: `pm-sim observable-target-redaction`, XCTest sanitizer/export parity, and `scripts/test-observable-target-redaction.py` verify unchanged query forwarding and private snapshots/logs across success, body-limit rejection, and connection failure, using ephemeral loopback fixtures.

### Local Proxy Port Hijack

Asset: localhost listener availability and system proxy correctness.

Boundary: clients connect to local HTTP/SOCKS/DNS/PAC listeners; system proxy settings point clients at those listeners.

Existing controls: listeners bind loopback by default; gateway mode is explicit; port validation occurs before helper/relay casts; `ready.json` and snapshots expose actual bound ports; port retry and restart paths recover quick restarts.

Admission bounds: HTTP and SOCKS5 share `inboundConnectionMaxLimit`, including idle accepted peers. SOCKS greeting and CONNECT-request parsing share a ten-second total deadline, which partial progress cannot reset; negotiation buffering is capped at the protocol maximum. Lowering the admission cap rejects new arrivals without evicting existing sessions.

Client-chosen names: a SOCKS5 domain name (ATYP 3) must be a host, an IP address or a domain name with an optional trailing dot (`HostSyntax.isHost`), before any log line, event, routing decision or dial uses it. Anything else, such as a name holding CR, LF, a space, `=`, `@`, `?` or `#`, gets reply 0x01 and one rate-limited `connection.socks5_name_rejected` event that carries the name's length, never its text (#309). An IP literal holding a NUL is refused, because `inet_pton` stops reading at the NUL. CONNECT targets get the same protection from #313's check.

Current gaps: daemon-first LaunchAgent ownership and socket/control-plane lifecycle are not shipped yet, so the GUI still owns runtime lifetime in app mode.

Planned work: the LaunchAgent daemon, control socket, atomic snapshot file, watchdog restart, and graceful upgrade.

### Helper Privilege Escalation

Asset: privileged system proxy, DNS, resolver, and relay operations.

Boundary: app-to-helper Unix socket / IPC contract.

Existing controls: helper commands are versioned and validated in `ConduitShared`; socket permissions and peer validation restrict access; port values are validated before relay startup; legacy unversioned requests are rejected.

Location-scoped writes (#110) use helper protocol v5 and one bounded
`compare-network-settings` request (65 KiB, UUID location/service IDs). Only the
HTTP/HTTPS/PAC/bypass fields and DNS ServerAddresses are mutable; proxy-auth fields,
search domains, SOCKS settings and other protocol keys are preserved. The helper
locks SCPreferences without waiting and validates active-set identity when required,
set membership and expected managed values before committing. It never selects a
location. Older helpers cannot receive a service-name or AppleScript fallback for
this operation. At loginwindow, the last admitted user may only remove loopback
listener fields or disable those endpoints; corporate endpoints and bypass lists
are excluded. Installing prior values waits for login. Recovery is journaled before writes,
compares previous/intended generations and preserves external edits. Ambiguous
legacy prior values are never assigned to a guessed location. Hardware/VPN
validation and reinstalling the v5 helper remain deployment requirements.

DNS entry ([0082](decisions/0082-one-temporary-dns-entry.md)). The helper publishes one temporary entry
that makes macOS ask `127.0.0.1:53` first. A caller can only ask for that entry: its address, port and
place in the store are the helper's own. The caller supplies the forwarder's port on loopback and, under a
full-tunnel VPN, the service and servers it expects. The helper publishes only when they match what macOS
itself reports, takes the failover servers from there, and never sends a lookup to a server that only the
caller named. The entry goes when the caller's process exits, when the helper stops, and within 30 s when
nothing answers on the forwarder's port. A same-user program that the caller pin does not exclude could
still ask for it, and so answer the Mac's lookups while it runs, as it could change DNS settings before.
No command writes DNS servers by service name any more.
If macOS refuses to remove the entry without a VPN, the relay asks the network's own DNS servers until the
entry is gone, as the Mac would without it.
Residual: the helper knows the forwarder by its loopback port. If Conduit keeps running and its forwarder
dies, another local program can take that port, answer the probe and so answer the Mac's lookups. It has to
run on the Mac already, and the entry goes when Conduit stops its DNS, starts it on another port or exits.

Caller identity (#46). The console-user uid says whose process is asking, not which program. When `install-helper.sh` finds `/Applications/Conduit.app` signed with a real certificate (the self-signed "Conduit Local Signing" identity from `scripts/create-signing-identity.sh`), it writes `/Library/Application Support/io.github.srps.Conduit/helper-callers.req`, root:wheel 0644 in a root:wheel 0755 directory: `certificate leaf = H"<sha1>" and (identifier "io.github.srps.Conduit" or identifier "io.github.srps.Conduit.Daemon")`. The helper reads it once at start, without following links, and checks owner and mode on the descriptor it reads. For every connection, before the request is read, it takes the peer's audit token from the socket (`LOCAL_PEERTOKEN`), resolves the code with `SecCodeCopyGuestWithAttributes`, and checks it with `SecCodeCheckValidity` against the pin; the program must also be signed with the hardened runtime, because a same-uid process could otherwise start the genuine app with `DYLD_INSERT_LIBRARIES`. The audit token carries the pid version, so a recycled pid cannot stand in for the caller. Nothing the peer sends is used to identify it. A refusal is `unauthorized`, with a message naming the rule and the fix; the wire contract is unchanged.

- Unenforced mode: no pin (never installed with a signed app, or an ad-hoc app at the last install). Admission is by uid alone as before; the helper logs a warning once per start and records each peer's identity.
- Untrusted pin: a pin or directory not owned by root, writable by group or others, a symlink, oversized, or not a compilable requirement. Every caller is refused, teardown included, until `sudo ./install-helper.sh` is rerun. Admitting on it would make "chmod the pin" a downgrade, and its content cannot be vouched for.
- Audit: one unified-log line per connection with pid and uid from the token (diagnostic only), signing identifier, cdhash prefix, runtime flag, identity verdict, command and outcome. The outcome is a fixed category (`HelperAuditOutcome`: `ok`, `invalid-arguments`, `command-failed`, `refused-not-pinned`, …), never an error message: those echo request values back, and the line must carry nothing the peer chose. The one peer-chosen field, the signing identifier, is reduced to bundle-identifier characters and bounded. Successful pings go to the `info` level, which is not persisted by default.
- Settings: **Install Helper** runs the installer the app ships, `Contents/Resources/install-helper.sh --source installed --app <running app>`, behind one admin prompt (#121). The pin is derived from the running app wherever it is, and the installer's `codesign --verify -R` check refuses a pin that would not accept that app, so an install from Settings cannot lock out the app that ran it. A caller-identity refusal (its `errorMessage` starts with `caller identity: `) shows "not accepting this build" with the helper's message and offers "Reinstall Helper", which re-pins to this build. An ad-hoc build has no certificate to pin: the install removes the pin, and Settings shows the helper as open to any program of the user. The install's outcome is `helper.installed` (`caller_policy=enforced|unenforced|unchanged`).
- Install source: the installer and helper copied as root come from the running app's bundle. A same-uid process that can rewrite that bundle could substitute either before the user enters the password, as it already could the helper binary the earlier Settings install copied; the admin prompt is the boundary. Installing from `/Applications` keeps the bundle root-writable only.
- Key handling: `create-signing-identity.sh` never writes the private key unencrypted. The key is generated under a transfer passphrase the user chooses, which reaches `openssl` only through file descriptors; the key is held in the shell and exported straight to PKCS#12; `security import` asks for the passphrase in its own dialog rather than taking `-P`; temporaries are removed on every exit. `scripts/test-create-signing-identity.sh` checks this against stand-in tools.
- Residual: the identity is only as private as the login keychain holding its key. `create-signing-identity.sh` leaves the key's access list empty, so every signing asks the user; a key that `codesign` may use silently (`--codesign-without-prompt`, or "Always Allow" at that prompt) can be used by any same-uid process to sign its own code with the pinned certificate. The pin raises the bar from "run any binary" to "get the user to release the signing key", which is the most a self-signed local identity can give. Developer ID signing and `SMAppService` remain the long-term route.

TCP relay shutdown preserves descriptor ownership: stop retires the session registry and shuts sockets down under its lock, but only session workers close their descriptors after their last I/O. Nonblocking listener accepts are guarded by the listener generation under the same lock as close. This prevents evicted workers from reading, writing, or accepting on descriptor numbers reused by another connection. The DNS relay's UDP half follows the listener's model: its sockets are nonblocking, every datagram read or send happens under the lifecycle lock after a generation check, and stop closes under that lock, so the port is free when stop returns and an evicted loop cannot consume or answer a datagram on a reused descriptor number. Target-connect deadlines remain separate work.

The helper serves one connection at a time, so what one peer can make it wait is what every other client waits. A request must arrive within a monotonic deadline on the whole request (5 s, 1 MiB), not on each read, and a reply must be accepted within one too; the socket is nonblocking, so neither a peer that drips bytes nor one that stops reading holds the loop. A peer that will be refused whatever it sends (root, not the console user, or nobody remembered at the loginwindow) is given 1 s and 64 KiB, and its request is never decoded. It is still read, so the refusal reaches a client that was mid-write instead of a broken pipe.

Current gaps: subprocess duration and output are not bounded, and the client side has no transaction deadline and still waits on the main actor (#47). A same-UID process is admitted like the app while the caller pin is not installed (#46). Connections are still served serially, so a peer that reconnects continuously can delay others by its allowance per queued connection. Every `PrivilegeClient` call does not yet emit a dedicated `auth.privilege_request` event.

Planned work: privileged-action audit trail and eventual `SMAppService` signed helper.

### IPv6 Family Confusion

Asset: metadata blocklist correctness and no-proxy/CONNECT target validation.

Boundary: client-supplied hostnames/IP literals and resolved addresses.

Existing controls: IPv6 metadata blocking is canonicalized; SOCKS5 supports ATYP 4; host/port parsing uses structured URL and socket address helpers where available.

Current gaps: ongoing coverage should include mixed IPv4-in-IPv6, zero-compression, and case variants whenever routing code changes.

Planned work: keep metadata and SNI property tests in the security gate.

### SNI And CONNECT Host Mismatch

Asset: target integrity for transparent proxying and TLS certificate validation by the client.

Boundary: transparent TCP proxy peeks TLS ClientHello SNI while preserving end-to-end TLS.

Existing controls: `SNIParser` validates per-label hostnames, rejects malformed handshakes, and never terminates TLS. Transparent proxy preserves the real hostname for CONNECT rather than requiring clients to use `localhost`.

Current gaps: random-garbage false-positive coverage was missing before the security-hardening work.

Planned work: deterministic SNI fuzz/property tests and continued pm-sim coverage for transparent proxy paths.
