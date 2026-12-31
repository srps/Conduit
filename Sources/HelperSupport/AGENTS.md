# HelperSupport

The helper's DNS policies, without its SystemConfiguration session. `ConduitHelper` runs them over the real store; `FakeMachine` and pm-sim run them over `FakeVPNDNSStore`.

- Decision 0049: `VPNDNSOverridePublisher`, its store protocol `VPNDNSStore`, the relay protocol `VPNDNSFailoverRelay` that `DNSFailoverRelay` conforms to here, and the start-up report of a legacy record, which writes nothing.
- Decision 0077: `DNSRelayKeeper` decides whether port 53 serves Conduit or the network's DNS servers. `DNSRelayRecord` is what a restarted helper reads. `OwnerExitWatch` reports the exit of the Conduit that started a relay.

- Depends on `ConduitShared` (the IPC values it reports, the root-owned file) and `ProxyKernel` (the relays). The kernel never imports it.
- No machine side effects in a policy: the store, the relay and the record come in through their protocols. `DNSRelayRecordFile` writes one file, and only `ConduitHelper` and its tests create one.
- Single-threaded by contract: the helper calls it from its one loop, `FakeMachine` from under a lock.
