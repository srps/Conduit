# ConduitControl

The control service behind every Conduit control client (decisions 0014 and 0078): admission, operations and their outcomes, observation, paged collections, and the in-memory transport that runs the shared codec over them.

- The service never decides what a command does. A host conforms to `ControlCommandOwner` and owns intent, lifecycle and events. `RuntimeHost` is the one conformer today.
- Do not depend on `PlatformMac` or `ConduitRuntime`. `pm-proxy` is to serve this protocol, and it must not be able to change the machine.
- Wire values, the codec and the clients live in `ConduitShared`. The private settings channel lives in `ConduitRuntime`, because it carries the host's own values; the ordinary transport does not know it.
- Every retained structure has a count bound and a byte bound in `RuntimeServiceLimits`.
- Members are internal, for `@testable` tests. Mark one `package` only when a host or a transport outside this target needs it.
