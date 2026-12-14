# 0021: Bound configuration resources at update and startup boundaries

- Date: 2026-10-24
- Decision: accepted (owner, 2026-10-24, #186 configuration resource profile checkpoint)
- Implementation: implemented
- Validation: none
- Supersedes: 0019
- Superseded by: none

## Context

Decision [0019](0019-private-configuration-frame-budget.md) bounded the complete
private frame at eight MiB but retained the prior startup validator and selected
no collection limits. A synthetic valid 8,102,178-byte request with 2.7 million
empty DoH entries reached 574,554,112 bytes whole-process peak RSS while the probe
retained all pipeline forms. The owner explicitly rejected such a supported
shape and selected domain limits and startup enforcement in
[#186](https://github.com/srps/Conduit/issues/186). Claude reviewed the policy on
the owner's verified claude.ai Max subscription; Codex reviewed source and probes.
The [bounds review](../design-runtime-configuration-bounds-review.md) records
alternatives and measurement limits. The peak is neither disk usage nor a
prediction of the running app's footprint.

## Decision

Retain one private frozen configuration request and the complete **8,388,608-byte
frame cap**, including framing/envelope, from 0019. No chunks or snapshot registry.
Keep v1's 16KiB cap and leave ordinary v2 observation/page limits separate.
Use one global active private body/decode, with independent work and capacity for
Stop/status. Refuse busy input before reserving another complete body. Batched
transport and off-owner parsing must also bound work, not just collection size.

Apply this fixed domain-resource profile to ordinary updates, import and startup:

| Resource | Hard ceiling |
| --- | ---: |
| DoH providers | 8 |
| DNS servers per domain entry | 8 |
| Upstream proxies | 32 |
| Configured tunnel definitions | 128 |
| DNS domain entries | 256 |
| DNS intercept rules | 256 |
| Allowed proxy clients | 256 |
| Forced-proxy patterns | 256 |
| Bypass patterns | Existing 256-entry, 253 UTF-8 byte/entry, 8192 encoded-byte bounds |
| Display text/profile labels | 1024 UTF-8 bytes |
| Private URL values | 16384 UTF-8 bytes |
| Runtime configuration file read | 8,388,608 bytes |

Tunnels are local native-protocol forwards, such as MongoDB/Postgres, not active
connections. Use 64 definitions as the primary performance case and verify up
to double that: 128 is the hard ceiling. Disabled definitions count too.
Retain stricter existing domain/address grammars. Inventory all remaining
identity/path/string/array fields before claiming complete coverage; this record
does not silently select arbitrary new semantic caps for uncovered fields.

Share neutral resource policy across boundaries without importing control DTOs
into ProxyKernel. Count decoded UTF-8 bytes for escaped JSON strings and physical
bytes independently for frame/file budgets. Reject over-limit array/string input
before generic JSON materialization or typed DTO construction. Bound actual file
reads, including growth during a read, rather than relying on stat metadata.
Preserve legacy file migration and unknown-field compatibility where possible
with bounded scanning; bring a required compatibility change back for a decision.

Ordinary over-limit updates fail explicitly before saving/admission. Startup
refuses an over-limit file with a bounded field/limit diagnostic and preserves
the original bytes: no truncation, auto-rewrite or silent removal of definitions.
Stage validation before migration writes. Keep save-before-apply, exact component
receipts, and Stop/Quit exceptions from 0015; a deadline cannot release a physical
write or its writer authority. Keep private values out of ordinary events/status.

## Alternatives

- **Frame-only cap and post-decode validation:** dense small values expand into
  many objects before refusal, as the unsupported stress probe demonstrated.
- **Optimize packed storage for millions of endpoints:** unsupported product
  shape; first measure the selected useful configurations and release temporary
  representations promptly.
- **Grandfather oversized startup files:** preserves prior acceptance but bypasses
  the resource policy and retains the allocation/runtime risk. Owner chose
  startup enforcement with preservation and an explicit error.
- **Ignore oversized disabled features:** still reads/materializes unsupported
  input and creates lossy round trips. A bounded editor/recovery workflow can be
  considered separately.
- **Chunking:** bounds individual transport buffers but adds reassembly state and
  does not remove decoded configuration memory. Separate control capacity and a
  bounded complete request remain selected.
- **4096 forced-proxy patterns / 16 upstreams:** lack of matcher evidence favors
  256 patterns; the owner's current 11 upstreams supports 32 for useful headroom.
- **2048-byte private URLs:** the helper's machine autoproxy limit uses Swift
  characters and a different contract; it is not a general private URL budget.

## Consequences

Some files previously accepted at startup will now be refused, but preserved for
recovery. Entry/byte limits constrain accepted shape; eight MiB is not an RSS cap.
During a transfer the original, wire and decoded forms can overlap. Release them
as each stage finishes and measure supported worst cases before adoption. A
provider count limit does not establish a global DNS HTTP-attempt budget or pick
scheduler semantics. Listener/connection/runtime memory remains separately bound.

## Invariants and verification

Test exact-limit and one-over cases for every field, escaped/multibyte strings,
malformed/unknown large values, and stage witnesses proving refusal precedes
Foundation typed decode. Verify actual bounded reads under growth, import/load
parity, legacy migration, and unchanged rejected files. Measure release sender
and receiver lifetimes with 64 and 128 tunnel definitions; distinguish idle
configuration storage from temporary update cost and active runtime resources.
Test busy peers without allocating N bodies and independently exercise Stop/status
responsiveness during transfer/decode/save. Model capacity/supersession against
production code as the engine is introduced. Do not call a codec-only test proof
of global admission, physical write quiescence or running-app memory.

## Implementation evidence

Runtime file adoption is implemented in
[ProxyConfigPersistence.swift](../../Sources/ProxyKernel/Support/ProxyConfigPersistence.swift):
load/reload, migration, import and pm-proxy argv input share a bounded regular-file
reader and schema-aware filter. Known field checks precede typed expansion; unknown
and later duplicate values retain strict grammar through the shared lexical cursor.
Legacy extraction reuses one frozen document and stages candidates before writes.
[ConfigurationFileBoundaryTests.swift](../../Tests/ConduitTests/ConfigurationFileBoundaryTests.swift),
[ConfigurationFileGateTests.swift](../../Tests/ConduitTests/ConfigurationFileGateTests.swift)
and [ScenarioConfigFileBoundary.swift](../../Sources/pm-sim/ScenarioConfigFileBoundary.swift)
cover refusal and original-byte preservation. See the
[combined verification record](../archive/verification-configuration-boundary-2026-10-24.md).

Partial, for the private request boundary and the kernel's typed check only:

- Scanner count, item, and aggregate bypass-width checks, and the token guard: [PrivateJSONScanner.swift](../../Sources/ConduitShared/PrivateConfiguration/PrivateJSONScanner.swift). The shared ceilings and the canonical width counter are in [DomainResourceLimits.swift](../../Sources/ConduitShared/DomainResourceLimits.swift).
- Typed checks over the private request and over `ProxyConfig`: [PrivateConfigurationResourceCheck.swift](../../Sources/ConduitShared/PrivateConfiguration/PrivateConfigurationResourceCheck.swift) and [ConfigResourceLimits.swift](../../Sources/ProxyKernel/Models/ConfigResourceLimits.swift).
- Tests: [ConfigurationResourceCanonicalWidthTests.swift](../../Tests/ConduitTests/ConfigurationResourceCanonicalWidthTests.swift), [ConfigurationResourceLimitsTests.swift](../../Tests/ConduitTests/ConfigurationResourceLimitsTests.swift), [PrivateConfigResourceReviewTests.swift](../../Tests/ConduitTests/PrivateConfigResourceReviewTests.swift), and [PrivateConfigGrammarDifferentialTests.swift](../../Tests/ConduitTests/PrivateConfigGrammarDifferentialTests.swift).
- Headless scenario: [ScenarioConfigResourceBounds.swift](../../Sources/pm-sim/ScenarioConfigResourceBounds.swift).
- Codec notes: [private-configuration-codec.md](../private-configuration-codec.md), "Canonical bypass width and token guard".

"Encoded bytes" means the default output of `JSONEncoder`, counted without a buffer. The app's `ProxyBypassSyntax` uses the shared canonical byte counter, and tests pin it to the same boundary.

Sidecar adoption is implemented under [0026](0026-bounded-platform-and-preferences-files.md):
platform/preferences inputs share the file gate and their 128 KiB cap; raw browser-URL
checks precede fallback and typed decoding. See
[ConfigSidecarBoundaryTests.swift](../../Tests/ConduitTests/ConfigSidecarBoundaryTests.swift)
and the [sidecar verification record](../archive/verification-config-sidecar-boundary-2026-10-24.md).

Remaining: global private-body admission;
supported-case memory/latency; writer coverage and Stop/status responsiveness.
Does not prove: complete all-boundary enforcement,
working-memory maxima, actual write quiescence or real-machine behavior.

Runtime-file replacement read-back (2026-10-24): the package `ConfigurationFileReader.read(at:limit:)` lets the verified replacement's pre-read and read-back use the same reader, with the approved 8 MiB ceiling as the pre-read limit. The read-back limit is `max(staged length, observed prior length)`, and the reader adds its single probe byte. A larger unchanged prior therefore reads back in full after a failed write. The store core now consumes the conditional replacement through StateRootSession (PRs232/242). Sidecar reads/replacements use their separately selected 128 KiB budget under0026; app/daemon startup takes the OS lease under0028. Actual host/store adoption and complete shutdown/writer accounting remain open. See [the verification note](../archive/verification-runtime-file-replacement-2026-10-24.md).

Remaining (2026-12-14 audit, #369): the supported-case measurement this record asks for before adoption was never run. It is owned by [#374](https://github.com/srps/Conduit/issues/374). The audit named it as the only open item: the one global private body is [`RuntimePrivateCustody`](../../Sources/ConduitRuntime/RuntimePrivateEditor.swift), Status and Stop answer during a held transfer in [`RuntimeActorFairnessTests`](../../Tests/ConduitTests/RuntimeActorFairnessTests.swift), and writer coverage is [0017](0017-exclusive-state-directory-writer.md)'s completed store adoption.

Completed (2026-12-14, #374): the supported-case measurement, once, on a release build of commit 00e20a2c, on an Apple M4 Pro with 24 GB of RAM. Another build ran on the machine at the same time, so the latencies carry its noise.

Configurations. *Limits* fills every ceiling in [`DomainResourceLimits`](../../Sources/ConduitShared/DomainResourceLimits.swift) at its byte maximum where the stricter grammar allows: 32 upstreams, 128 enabled tunnels (a quarter proxied), 256 DNS entries of 8 servers, 256 intercept rules, 256 allowed clients, 256 forced-proxy patterns, 256 bypass entries at exactly 8,192 encoded bytes, 8 DoH providers and the PAC and health URLs at 16,384 bytes, every label and identity at 1,024 bytes, every host at 253 bytes and every wildcard pattern at 255, and 16 trusted and 16 dismissed networks with all their servers, domains and pins. It passes `resourceViolation()`, `validate()`, the store's staging and the bounded file reader, and its `config.json` is 1,402,837 bytes. *Typical* has 64 enabled tunnels with short labels, 11 upstreams, 6 DNS entries of 2 servers, 30 bypass and 10 forced-proxy entries (22,900 bytes). *Baseline* is the generic default (2,480 bytes). Every port is ephemeral except the tunnels' fixed local ports, and hosts are `*.example.invalid`.

Method. Memory is physical footprint, the measure Activity Monitor and memory pressure use: idle and peak from `vmmap --summary` 30 s after start, and for `pm-proxy` also the peak from `/usr/bin/time -l` at exit. `ps -o rss` is shown for comparison only: it counts shared framework pages and leaves out compressed and graphics memory, so it neither adds up nor tracks footprint. `pm-proxy` ran as `--state-dir <copy> --port 0 --dns-port 0 --status-interval 2`, 5 runs each. The app is the dev bundle, run with `--dev-state-dir <copy> --start` (proxy, DNS and tunnels running over `FakeMachine`), 4 runs each, with the menu bar only and with the window open on `--section tunnels`. `bundle-app.sh --dev` builds debug only, so this bundle came from a copy of the script with `-c release -Xswiftc -DDEBUG`: release optimization with the dev composition compiled in. The editor path ran in a temporary `pm-sim` harness, not kept: the production composition the app uses (`RuntimeHost.open` over `FakeMachine`, `makeInMemoryControlClient(profile: .inProcessApp())`), runtime started, then 20 saves per configuration (plus one warm-up) that change the profile name and ask `applyWhileRunning` for all three modules. Each save maps its request inside `PrivateEditorClient.submit`, as `RuntimeEditorSession` does. Latency runs from before the mapping to the `configurationSettled` receipt on the live stream; every receipt was persisted and `applied`. A sampling thread read `malloc_zone_statistics` (live heap bytes) and `proc_pid_rusage` footprint every 0.5 ms. The cost of a save is the peak over the median of the 200 ms before it, and it counts as released at the last sample above 10 % of that excess.

| Measure | Baseline | Typical (64 tunnels) | Limits |
| --- | ---: | ---: | ---: |
| `pm-proxy` idle footprint, MiB | 5.4 (5.4–5.5) | 7.4 (7.4–8.4) | 15.4 (13.4–15.5) |
| `pm-proxy` peak footprint, MiB | 6.2 (6.1–6.2) | 8.3 (7.6–8.6) | 15.6 (13.5–16.1) |
| `pm-proxy` idle / peak RSS, MiB | 17.7 / 18.4 | 19.6 / 20.4 | 23.5 / 26.8 |
| App idle footprint, menu bar, MiB | 35.5 (34.7–35.8) | 35.2 (34.9–36.4) | 56.3 (56.0–56.8) |
| App peak footprint, menu bar, MiB | 37.2 (36.9–39.7) | 37.5 (37.2–38.0) | 57.9 (57.2–58.3) |
| App idle footprint, Tunnels window open, MiB | 56.7 (55.2–57.4) | 198.4 (197.1–198.6) | 341.0 (338.2–343.4) |
| App peak footprint, Tunnels window open, MiB | 58.8 (58.3–59.1) | 199.4 (198.5–200.2) | 342.1 (340.3–344.8) |
| One editor save, live heap peak, MiB | 0.05 (0.05–0.11) | 0.17 (0.10–0.65) | 7.70 (7.68–8.62) |
| One editor save to applied receipt, ms | 25 (2–1,088) | 23 (8–51) | 187 (68–892) |

Medians, with the range in parentheses.

Reading. The values themselves are small: at the limits `pm-proxy` holds about 10 MiB more than the default and the menu-bar app about 21 MiB more, since the app keeps the editor's draft and ledger baselines beside the host's applied and saved copies. The temporary cost of one update at the limits is 7.7 MiB of heap, about 5.5 times the file: the draft, the mapped request, the wire frame, the decoded request, the staged file and its read-back overlap. In 19 of 20 saves it was back within 10 % of the excess before the receipt reached the client; the twentieth was other heap activity. Footprint does not fall that fast, because the allocator keeps freed pages for reuse: across the 20 saves the harness's footprint rose from 28 to 48 MiB and fell back to between 24 and 34 MiB, so it is bounded and does not grow with each save. Latency at the limits is dominated by mapping and encoding (admission median 65 ms) and the durable write. The baseline's range up to 1.1 s comes from the write on a nearly full disk under a concurrent build, not from configuration size; the typical case stayed under 52 ms.

The surprise is the Tunnels window: about 2.2 MiB per tunnel row (142 MiB for 64 rows, 284 MiB for 128). [`TunnelsSettingsView`](../../Sources/Conduit/Views/Settings/TunnelsSettingsView.swift) builds every row eagerly in a `VStack`, each with its own text fields, toggles and picker, so the cost is per row rendered, not per byte of configuration. That argues for lazy rows, not a smaller ceiling, and no limit is changed here; changing one needs a new record.

Does not prove: memory with the window open on another section, or after it closes; latency on an idle machine; the app's own save path through `AppState` and `RuntimeEditorSession` (the harness maps the request the same way but has no SwiftUI draft); daemon mode (#48); or behavior on another machine or OS.

## Open questions

The field inventory is completed by accepted [0022](0022-configuration-identity-path-and-host-bounds.md); its implementation is partial. Persistence precision/schema policy in #224 is
selected in [0023](0023-exact-schema-two-persistence.md) and implemented locally; store adoption remains separate. Revisit resource ceilings for a demonstrated supported
workflow, measured supported-case memory failure, or a changed matching/listener
model. A changed compatibility/capacity policy needs a new record. Later daemon
peer admission and total shutdown validation remain adoption gates.
