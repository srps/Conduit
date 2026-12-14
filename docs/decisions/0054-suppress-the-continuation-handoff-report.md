# 0054: Suppress the TSan continuation-handoff report in NIO's `get()`

- Date: 2026-12-08
- Decision: accepted (owner, 2026-12-08, #352)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The sanitizer soak has failed every week since 2026-11-02. The 0.7.0 commit's run (47823175584) failed both ThreadSanitizer jobs, and the release waits on them.

One of its reports is the continuation handoff tracked in #118. A read in `UnsafeContinuation.resume`, inside `EventLoopFuture.get()`'s callback on an event-loop thread, is paired with a write in `withUnsafeThrowingContinuation` on the awaiting task's thread, in the same 1,016-byte task allocation. No Conduit frame is on either stack.

Observed:

- [The Swift-only probe](../experiments/nio-concurrency/README.md) reproduces it with no Conduit and no NIO code (#118, 2026-10-29). Inline and await-first controls pass.
- On 2026-12-08 it reproduced again: in 4 of 4 runs with NIO 2.101.0 alone, and in every run of a standalone stdlib continuation resumed from a thread draining a lock-protected queue (Swift 6.4.2). It did not reproduce when the resume came through Dispatch, which TSan intercepts.
- Running the awaiting task on the event loop that completes the future (a task-executor preference, or an actor on that loop) removes it in 4 of 4 runs. A future from another loop still reports it in 4 of 4.

Assumed: the concurrency runtime orders a resume that arrives before the await with its own atomics, which TSan cannot see because the runtime is not instrumented. It is not established whether the cause is the instrumentation or the runtime (#118).

[`verification-nio-concurrency-2026-10-29.md`](../archive/verification-nio-concurrency-2026-10-29.md) recorded that no diagnostic is suppressed to make a gate pass, and #118 added no suppression for this report. A soak that is always red on this report hides new findings: a real cross-loop race in `DirectHTTPResponseForwarder` (fixed in #352) failed the soak on 2026-11-23 and 2026-11-30, and nobody acted on it.

## Decision

- `.tsan-suppressions` carries `race:EventLoopFuture.get()`. It matches a report only when one of its stacks runs through NIO's async bridge, whose callback calls `resume` and runs no Conduit code.
- This reverses the "no suppression" position for this one report only. Every other TSan report still fails the soak. No pattern names a Conduit symbol or a direct continuation that Conduit itself uses.
- #118 stays open. The entry is removed once a toolchain no longer reports the Swift-only probe.

## Alternatives

- **Keep the soak red on this report and track it in #118.** Rejected: an always-red job hid a real race for two weeks, and a release had to read the log to tell a known report from a new one.
- **Run every awaiting task on the loop that completes its future.** Rejected for now: it removes the report only when the task and the future share a loop. The `get()` calls are in lifecycle, test and simulator code whose futures come from many loops.
- **Use `withCheckedThrowingContinuation` instead of `get()`.** Rejected: the report goes away because that code is compiled inside the uninstrumented standard library, where TSan sees less. It hides the report without stating it.
- **NIO's global-executor takeover.** Not available: `unsafeTryInstallSingletonPosixEventLoopGroupAsConcurrencyGlobalExecutor()` returns false on Swift 6.4.

## Consequences

- The soak can go green, so a new report fails it visibly.
- Blind spot: a genuine race whose stack runs through NIO's `get()` callback is also suppressed. That callback only resumes a continuation, so the risk is a defect in NIO or the runtime, not in Conduit.
- The ByteBuffer entries already in `.tsan-suppressions` are unaffected. Their cause is a buffer crossing threads. [0055](0055-upstream-channels-on-the-client-loop.md) pins every dialed upstream to its client's loop, which removes most reports; pooled reuse across loops and the request-body spool still hand buffers across, so the entries stay.

## Invariants and verification

- With the entry, the soak reports no `withUnsafeThrowingContinuation` race whose other side is `EventLoopFuture.get()`. Evidence: the soak run on #352.
- Without the entry, the Swift-only probe in [`continuation-handoff.swift`](../experiments/nio-concurrency/continuation-handoff.swift) still reports the race. Once a toolchain stops reporting it, this decision is superseded and the entry is deleted.
- Disproved by a report this entry suppresses that has a Conduit frame on either stack.

## Implementation evidence

[`.tsan-suppressions`](../../.tsan-suppressions) carries the entry and its rationale, and [`sanitizer-soak.yml`](../../.github/workflows/sanitizer-soak.yml) reads it through `TSAN_OPTIONS`.

Does not prove: that the cause is instrumentation rather than a runtime bug, or that Xcode 26.6's runtime behaves as Swift 6.4.2 does beyond the same report reproducing on both.

## Open questions

None.
