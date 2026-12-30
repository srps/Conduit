# ConduitControl

The control service behind every Conduit control client (decisions 0014 and 0078): admission, operations and their outcomes, observation, paged collections, the in-memory transport that runs the shared codec over them, and the Unix socket server above it.

- The service never decides what a command does. A host conforms to `ControlCommandOwner` and owns intent, lifecycle and events. `RuntimeHost` is one, and `HeadlessControlOwner`, which `pm-proxy` serves, is the other. A command that needs the machine is refused there.
- Do not depend on `PlatformMac` or `ConduitRuntime`. `pm-proxy` serves this protocol, and it must not be able to change the machine.
- Wire values, the codec and the clients live in `ConduitShared`. The private settings channel lives in `ConduitRuntime`, because it carries the host's own values; the ordinary transport does not know it.
- `RuntimeSocketServer` moves frames. A new command needs no change there. When it cannot tell whether a request was admitted, it closes the connection without an answer, and the client looks the request up.
- Do not wait on the service with a far deadline. Its timers are task sleeps, and a cancelled sleep stays in memory until its deadline (#587). Wait in short turns.
- Every retained structure has a count bound and a byte bound in `RuntimeServiceLimits`.
- Members are internal, for `@testable` tests. Mark one `package` only when a host or a transport outside this target needs it.
