# 0065: A saved Start waits briefly for the configuration store

- Date: 2026-12-26
- Decision: accepted (owner, 2026-12-26, #419)
- Implementation: implemented
- Validation: none
- Supersedes: none
- Superseded by: none

## Context

The configuration store runs one operation at a time, and refuses a second at once. A DNS Stop shows DNS as stopped before its own save has finished. A Start pressed in that moment was refused as `store_busy`, and nothing tried it again, so DNS stayed off (#419).

The owner decided that Conduit waits and starts DNS anyway.

## Decision

- **A saved Start waits.** When the store is busy, the Start waits until it is free, at most 5 seconds, and then reads and saves its input as before. This is the "obtains capacity" of 0037: nothing is captured while it waits.
- **Every module.** DNS, the proxy and tunnels share one Start, so all of them wait.
- **A newer Stop or Start still wins at once.** It ends the waiting Start, which does not wait for the store any longer.
- **At the limit** the Start is refused as `store_busy`, as before.
- **It is recorded.** `config.start_waited_for_store` says how long the Start waited and how it ended.

## Alternatives

- **Show DNS as stopped only once its save is done.** Every other operation that holds the store, such as a reload, would still refuse the Start.
- **A queue in the store.** Every caller would then wait, and the store would need an order, a limit and a way to cancel.
- **Let an editor's Apply wait too.** It names the exact saved versions it was edited from, and the operation it would wait for may replace them. It keeps its immediate "try again" answer.

## Consequences

- A Start can take up to 5 seconds longer before it is refused.
- The wait checks the store every 20 ms, so a Start can begin that much later than the store allows.

## Invariants and verification

- `testADNSStartWaitsForTheStopSaveThatHoldsTheStore`, `testAStopEndsAStartThatWaitsForTheStore` and `testTheWaitForTheStoreEndsAtItsLimitAndAFrozenRequestDoesNotWait` hold the store and check each rule.
- `pm-sim runtime-host-effects` turns DNS off and on again while the Stop's save is held, through the actual host.
- What would disprove the design: `outcome=store_busy` in the events of a real machine.

## Implementation evidence

- [`RuntimeConfigurationWorkflow.swift`](../../Sources/ConduitRuntime/RuntimeConfigurationWorkflow.swift) and [`RuntimeHostLifecycle.swift`](../../Sources/ConduitRuntime/RuntimeHostLifecycle.swift).
- For #464, [ConfigurationWorkflowPhaseTests](../../Tests/ConduitTests/ConfigurationWorkflowPhaseTests.swift) holds a reload and runs the next poll at 5.010 seconds. The store records when its current free interval began. A release at 4.999 seconds lets the Start prepare. A release at 5.000 or 5.001 seconds returns `store_busy` without a capture or write. The polling interval can delay observation without extending admission.

Does not prove: that the limit suits a slow disk; no real machine has recorded a wait yet.

## Open questions

None.
