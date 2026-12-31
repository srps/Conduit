// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import ProxyKernel
import ConduitShared
import HelperSupport
import SystemConfiguration
import Security

package struct FakeUpdatePreflight: UpdatePreflighting {
    package let failure: String?
    package init(failure: String? = nil) { self.failure = failure }
    package func check(_ candidate: UpdateCandidate) async throws {
        if let failure { throw UpdatePreflightError(failure) }
    }
}

// The doubles the platform managers and both runtime hosts are tested
// against, and the machine the app's `--dev` launch mode runs over. They
// live in Sources rather than Tests for the same reason
// `FakeVPNStatusObserver` sits next to its protocol in `ProxyKernel`: the
// dev instance is an executable, and SwiftPM lets nothing but a test
// target import another executable or a test target. One copy each: the
// suite used to carry a private recording privilege client per test file,
// and the host harness needs the same recorder plus a machine model behind
// it.

// MARK: - RecordingPrivilegeClient

/// Records every privileged operation in order and fails the ones it is told
/// to. Recording happens before the failure, so a test can see what was
/// attempted as well as what landed.
package final class RecordingPrivilegeClient: PrivilegeClient, @unchecked Sendable {
    /// The refusal a scripted failure throws. Names the domain when the
    /// operation carried one, because the resolver tests match on it.
    package struct Refused: PrivilegeOperationFailure, LocalizedError {
        var refusedBeforeExecution: Bool { true }
        let operation: PrivilegedOperation
        let subject: String?
        package var errorDescription: String? { "helper refused \(subject ?? operation.rawValue)" }
    }

    private let lock = NSLock()
    private var _commands: [(command: PrivilegedOperation, values: [String])] = []
    private var _batches: [[PrivilegedBatchStep]] = []
    private var _mainThreadOperations: [PrivilegedOperation] = []
    private var _failing: Set<PrivilegedOperation> = []
    private var _failingDomains: Set<String> = []
    private let error: Error?

    /// - Parameter error: thrown by every call, for a client that is down
    ///   altogether (no helper installed, socket refused).
    package init(error: Error? = nil) {
        self.error = error
    }

    /// Every operation, batched or not, in the order it was requested.
    package var commands: [(command: PrivilegedOperation, values: [String])] {
        lock.withLock { _commands }
    }

    /// One entry per elevation, so a test can pin how many times a user
    /// would be prompted rather than only what was run.
    package var batches: [[PrivilegedBatchStep]] {
        lock.withLock { _batches }
    }

    /// The operations that were asked for on the main thread, where a real
    /// client's wait on the helper is a window that does not draw. A host
    /// that moved a path off the main actor pins it by finding none here.
    package var mainThreadOperations: [PrivilegedOperation] {
        lock.withLock { _mainThreadOperations }
    }

    /// Operations that fail whatever their values.
    package var failing: Set<PrivilegedOperation> {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }

    /// Operations whose first value (the domain, for the resolver writes)
    /// is in this set fail, so a test can put a failure in the middle of a
    /// batch and see what the rest of it did.
    package var failingDomains: Set<String> {
        get { lock.withLock { _failingDomains } }
        set { lock.withLock { _failingDomains = newValue } }
    }

    /// Answers as the helper does at the loginwindow: operations that set a
    /// value are refused with `.noConsoleUser`; clear, remove and stop land.
    package var atLoginwindow: Bool {
        get { lock.withLock { _atLoginwindow } }
        set { lock.withLock { _atLoginwindow = newValue } }
    }
    private var _atLoginwindow = false

    /// Answers as a helper whose caller pin refuses this build: every call, recorded first, is refused `.unauthorized` with this message.
    package var refusingCaller: String? {
        get { lock.withLock { _refusingCaller } }
        set { lock.withLock { _refusingCaller = newValue } }
    }
    private var _refusingCaller: String?

    /// The refusal a call gets while `refusingCaller` is set.
    package var callerRefusal: PrivilegeClientError? {
        refusingCaller.map { PrivilegeClientError.refused(.unauthorized, $0) }
    }

    /// The value lists of every recorded `operation`.
    package func commands(matching operation: PrivilegedOperation) -> [[String]] {
        commands.filter { $0.command == operation }.map(\.values)
    }

    package func reset() {
        lock.withLock { _commands.removeAll(); _batches.removeAll(); _mainThreadOperations.removeAll() }
    }

    package var relayStatus: DNSRelayStatus? {
        get { lock.withLock { _relayStatus } }
        set { lock.withLock { _relayStatus = newValue } }
    }
    private var _relayStatus: DNSRelayStatus?

    package func dnsRelayStatus() throws -> DNSRelayStatus? {
        if let error { throw error }
        if let callerRefusal { throw callerRefusal }
        return relayStatus
    }

    private var _vpnDNSOverrideRequests: [VPNDNSOverrideRequest] = []
    private var _vpnDNSOverrideReply: VPNDNSOverrideReply = .unsupported

    package var vpnDNSOverrideRequests: [VPNDNSOverrideRequest] {
        lock.withLock { _vpnDNSOverrideRequests }
    }

    package var vpnDNSOverrideReply: VPNDNSOverrideReply {
        get { lock.withLock { _vpnDNSOverrideReply } }
        set { lock.withLock { _vpnDNSOverrideReply = newValue } }
    }

    package func vpnDNSOverride(_ request: VPNDNSOverrideRequest) throws -> VPNDNSOverrideReply {
        try lock.withLock {
            _vpnDNSOverrideRequests.append(request)
            if let error { throw error }
            if let _refusingCaller { throw PrivilegeClientError.refused(.unauthorized, _refusingCaller) }
            return _vpnDNSOverrideReply
        }
    }

    package func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        try execute(batch: [PrivilegedBatchStep(operation, values)])
    }

    package func execute(batch: [PrivilegedBatchStep]) throws {
        let onMainThread = Thread.isMainThread
        let refusal: Error? = lock.withLock {
            _batches.append(batch)
            if onMainThread { _mainThreadOperations.append(contentsOf: batch.map(\.operation)) }
            _commands.append(contentsOf: batch.map { ($0.operation, $0.values) })
            if let error { return error }
            if let _refusingCaller { return PrivilegeClientError.refused(.unauthorized, _refusingCaller) }
            for step in batch {
                if _atLoginwindow {
                    let command = HelperCommand(step.operation)
                    if !HelperAdmission.isTeardownOnly(command), !HelperAdmission.isDNSReset(command, values: step.values) {
                        return PrivilegeClientError.refused(.noConsoleUser, "no console user yet")
                    }
                }
                if _failing.contains(step.operation) {
                    return Refused(operation: step.operation, subject: nil)
                }
                if let subject = step.values.first, _failingDomains.contains(subject) {
                    return Refused(operation: step.operation, subject: subject)
                }
            }
            return nil
        }
        if let refusal { throw refusal }
    }
}

// MARK: - FakeMachine

/// A described macOS machine standing in for the real one behind every
/// platform manager: it answers the `networksetup` and `launchctl` reads the
/// managers make and applies the privileged writes to its own model, so
/// `isApplied` / `isCleared` / `hasManagedState` read back what a scenario
/// actually did to it. Resolver files are written for real, into a scratch
/// directory, because `DNSManager` reads them straight off disk.
///
/// Unprivileged `networksetup` writes (the `/bin/sh` scripts) are refused
/// with the "requires admin" answer, so every write reaches the model
/// through the privilege client and is recorded there. That is also the
/// configuration a machine without admin rights presents.
package final class FakeMachine: PrivilegeClient, @unchecked Sendable {
    package struct ProxyEndpoint: Equatable {
        package var enabled = false
        package var host = ""
        package var port = ""

        package init(enabled: Bool = false, host: String = "", port: String = "") {
            self.enabled = enabled
            self.host = host
            self.port = port
        }
    }

    package struct Service: Equatable {
        var connected = true
        package var webProxy = ProxyEndpoint()
        package var secureWebProxy = ProxyEndpoint()
        var autoproxyURL = ""
        var autoproxyEnabled = false
        var bypassDomains: [String] = []
        package var dnsServers: [String] = []

        /// Whether anything on the service routes traffic through a proxy.
        package var routesThroughAProxy: Bool {
            webProxy.enabled || secureWebProxy.enabled || autoproxyEnabled
        }
    }

    /// Every privileged write, in order, and the failure switches.
    package let privilege = RecordingPrivilegeClient()
    /// Where the resolver files land. Hand this to the manager under test.
    package let resolverDirectory: URL

    private let lock = NSLock()
    private var serviceNames: [String]
    private var _services: [String: Service]
    private var _launchdEnvironment: [String: String] = [:]
    private var _relayStatusFailure: (any Error)?
    private var _failingSetenv: Set<String> = []

    /// The dynamic store as the helper's session sees it.
    package let vpnDNSStore = FakeVPNDNSStore()
    /// The relay the helper's key names; a scripted fake unless the caller hands in a real one.
    package let vpnDNSRelay: any FakeMachineFailoverRelay
    /// The relay on port 53; a scripted fake unless the caller hands in a real one.
    package let systemRelay: any SystemDNSRelaying
    /// The helper's record of a wanted relay. It outlives the helper.
    package let relayRecord = FakeDNSRelayRecord()
    private let vpnDNSLock = NSLock()
    private var vpnDNSPublisher: VPNDNSOverridePublisher!
    private var relayKeeper: DNSRelayKeeper!
    private var _relayOutcomes: [DNSRelayOutcome] = []
    private var _exitedPIDs: Set<pid_t> = []
    private var _vpnDNSOutcomes: [VPNDNSOverrideOutcome] = []
    private var _vpnDNSOverrideSupported = true
    private var _callerPID: pid_t = 4_242
    private var _resolverOrderIgnoresOwnKey = false

    package init(
        services: [String] = ["Wi-Fi"], resolverDirectory: URL,
        failoverRelay: (any FakeMachineFailoverRelay)? = nil, systemRelay: (any SystemDNSRelaying)? = nil
    ) {
        self.serviceNames = services
        self._services = Dictionary(uniqueKeysWithValues: services.map { ($0, Service()) })
        self.resolverDirectory = resolverDirectory
        self.vpnDNSRelay = failoverRelay ?? FakeDNSFailoverRelay()
        self.systemRelay = systemRelay ?? FakeSystemDNSRelay()
        try? FileManager.default.createDirectory(at: resolverDirectory, withIntermediateDirectories: true)
        vpnDNSPublisher = makeVPNDNSPublisher()
        relayKeeper = makeRelayKeeper()
        vpnDNSStore.onChange = { [weak self] in
            guard let self else { return }
            syncVPNDNSOverride()
            vpnDNSLock.withLock { self.relayKeeper.networkChanged() }
        }
    }

    /// The scripted relay, when no real one was handed in.
    package var fakeFailoverRelay: FakeDNSFailoverRelay? { vpnDNSRelay as? FakeDNSFailoverRelay }

    /// The scripted relay on port 53, when no real one was handed in.
    package var fakeSystemRelay: FakeSystemDNSRelay? { systemRelay as? FakeSystemDNSRelay }

    // MARK: State

    package func service(_ name: String) -> Service {
        lock.withLock { _services[name] ?? Service() }
    }

    package func describe(_ name: String, _ mutate: (inout Service) -> Void) {
        lock.withLock {
            var service = _services[name] ?? Service()
            mutate(&service)
            _services[name] = service
            if !serviceNames.contains(name) { serviceNames.append(name) }
        }
    }

    package var launchdEnvironment: [String: String] {
        get { lock.withLock { _launchdEnvironment } }
        set { lock.withLock { _launchdEnvironment = newValue } }
    }

    package var dnsRelayRunning: Bool {
        vpnDNSLock.withLock { systemRelay.isListening(.udp) }
    }

    package var dnsTCPRelayRunning: Bool {
        vpnDNSLock.withLock { systemRelay.isListening(.tcp) }
    }

    /// The TCP half of both relays, the one on `:53` and the failover relay.
    package var dnsTCPRelayBindFails: Bool {
        get { fakeSystemRelay?.tcpBindFails ?? false }
        set {
            fakeSystemRelay?.tcpBindFails = newValue
            fakeFailoverRelay?.tcpBindFails = newValue
        }
    }

    package func killDNSTCPRelay() {
        fakeSystemRelay?.killTCP()
        fakeFailoverRelay?.killTCP()
    }

    /// What a query to the relay's target finds, as the helper reports it. `nil`, the default, is a helper that predates
    /// `dns-relay-status`.
    package var relayTarget: DNSRelayTargetVerdict? {
        get { fakeSystemRelay?.target }
        set { fakeSystemRelay?.target = newValue }
    }

    /// Thrown by `dnsRelayStatus`, as a helper that cannot be reached would.
    package var relayStatusFailure: (any Error)? {
        get { lock.withLock { _relayStatusFailure } }
        set { lock.withLock { _relayStatusFailure = newValue } }
    }

    package func leaveRelayRunning(targetPort: Int) {
        fakeSystemRelay?.leaveRunning(port: targetPort)
    }

    /// Variable names whose `launchctl setenv` fails, as a launchd that
    /// refuses the write would: the environment apply's partial outcome.
    package var failingSetenv: Set<String> {
        get { lock.withLock { _failingSetenv } }
        set { lock.withLock { _failingSetenv = newValue } }
    }

    /// Contents of the resolver file for `domain`, or `nil` when none exists.
    package func resolverFile(for domain: String) -> String? {
        try? String(contentsOf: resolverDirectory.appendingPathComponent(domain), encoding: .utf8)
    }

    /// Writes a resolver file as a previous run would have, without recording
    /// anything: residue for a scenario to find.
    package func strandResolverFile(for domain: String, contents: String) throws {
        try contents.write(to: resolverDirectory.appendingPathComponent(domain), atomically: true, encoding: .utf8)
    }

    // MARK: Command runner

    private static let adminRequired = CommandResult(
        exitCode: 14,
        standardOutput: "",
        standardError: "** Error: The parameters were not valid. This operation requires admin privileges."
    )

    private static func failure(_ message: String) -> CommandResult {
        CommandResult(exitCode: 1, standardOutput: "", standardError: message)
    }

    private static func success(_ output: String) -> CommandResult {
        CommandResult(exitCode: 0, standardOutput: output, standardError: "")
    }

    package func run(_ launchPath: String, _ arguments: [String]) throws -> CommandResult {
        switch launchPath {
        case "/bin/sh":
            return Self.adminRequired
        case "/bin/launchctl":
            return runLaunchctl(arguments)
        case "/usr/sbin/networksetup":
            return runNetworksetup(arguments)
        case "/usr/sbin/scutil" where arguments == ["--dns"]:
            return Self.success(ScutilResolverOrder.render(first: firstResolver()))
        default:
            return Self.failure("unexpected command \(launchPath)")
        }
    }

    private func runLaunchctl(_ arguments: [String]) -> CommandResult {
        guard let verb = arguments.first else { return Self.failure("launchctl: no verb") }
        return lock.withLock {
            switch verb {
            case "setenv" where arguments.count >= 3 && _failingSetenv.contains(arguments[1]):
                return Self.failure("launchctl setenv \(arguments[1]): refused")
            case "setenv" where arguments.count >= 3:
                _launchdEnvironment[arguments[1]] = arguments[2]
                return Self.success("")
            case "unsetenv" where arguments.count >= 2:
                _launchdEnvironment.removeValue(forKey: arguments[1])
                return Self.success("")
            case "getenv" where arguments.count >= 2:
                // Real launchctl prints nothing and still exits 0 for an unset name.
                return Self.success(_launchdEnvironment[arguments[1]] ?? "")
            default:
                return Self.failure("unexpected launchctl verb \(verb)")
            }
        }
    }

    private var _failsServiceListing = false
    /// `networksetup -listallnetworkservices` fails, as it can mid-teardown, while every other command still runs.
    package var failsServiceListing: Bool {
        get { lock.withLock { _failsServiceListing } }
        set { lock.withLock { _failsServiceListing = newValue } }
    }

    private func runNetworksetup(_ arguments: [String]) -> CommandResult {
        guard let command = arguments.first else { return Self.failure("networksetup: no command") }
        return lock.withLock {
            if command == "-listallnetworkservices" {
                guard !_failsServiceListing else { return Self.failure("networksetup: could not list network services") }
                let lines = ["An asterisk (*) denotes that a network service is disabled."] + serviceNames
                return Self.success(lines.joined(separator: "\n"))
            }
            let name = arguments.count > 1 ? arguments[1] : ""
            guard let service = _services[name] else {
                return Self.failure("** Error: The parameters were not valid.")
            }
            switch command {
            case "-getinfo":
                return Self.success(service.connected ? "IP address: 192.0.2.10" : "IP address:\nSubnet mask:")
            case "-getwebproxy":
                return Self.success(Self.render(service.webProxy))
            case "-getsecurewebproxy":
                return Self.success(Self.render(service.secureWebProxy))
            case "-getautoproxyurl":
                return Self.success("URL: \(service.autoproxyURL)\nEnabled: \(service.autoproxyEnabled ? "Yes" : "No")")
            case "-getproxybypassdomains":
                return Self.success(
                    service.bypassDomains.isEmpty
                        ? "There aren't any bypass domains set on this network service."
                        : service.bypassDomains.joined(separator: "\n")
                )
            case "-getdnsservers":
                return Self.success(
                    service.dnsServers.isEmpty
                        ? "There aren't any DNS Servers set on \(name)."
                        : service.dnsServers.joined(separator: "\n")
                )
            default:
                return Self.failure("unexpected networksetup command \(command)")
            }
        }
    }

    private static func render(_ endpoint: ProxyEndpoint) -> String {
        "Enabled: \(endpoint.enabled ? "Yes" : "No")\nServer: \(endpoint.host)\nPort: \(endpoint.port)"
    }

    // MARK: PrivilegeClient

    package func dnsRelayStatus() throws -> DNSRelayStatus? {
        if let refusal = privilege.callerRefusal { throw refusal }
        if let relayStatusFailure { throw relayStatusFailure }
        if let fakeSystemRelay, fakeSystemRelay.target == nil { return nil }
        return DNSRelayStatus(try vpnDNSLock.withLock { try relayKeeper.status() })
    }

    package func vpnDNSOverride(_ request: VPNDNSOverrideRequest) throws -> VPNDNSOverrideReply {
        _ = try privilege.vpnDNSOverride(request)
        guard vpnDNSOverrideSupported else { return .unsupported }
        let caller = callerPID
        return try withVPNDNSPublisher { publisher in
            switch request {
            case .arm(let service, let servers):
                guard publisher.arm(service: service, servers: servers, owner: caller) else {
                    throw PrivilegeClientError.executionFailed("Invalid VPN DNS override")
                }
                return .armed
            case .disarm:
                publisher.disarm(.disarmed)
                return .disarmed
            case .status:
                return .status(publisher.status(caller: caller).map {
                    VPNDNSOverrideState(
                        serviceID: $0.serviceID, servers: $0.servers, published: $0.published, reason: $0.reason,
                        owned: $0.owned, port: $0.port
                    )
                })
            }
        }
    }

    package var vpnDNSOverrideSupported: Bool {
        get { lock.withLock { _vpnDNSOverrideSupported } }
        set { lock.withLock { _vpnDNSOverrideSupported = newValue } }
    }

    /// The pid the helper reads off each connection; a relaunched app is a new one.
    package var callerPID: pid_t {
        get { lock.withLock { _callerPID } }
        set { lock.withLock { _callerPID = newValue } }
    }

    /// A macOS that no longer puts a domainless supplemental resolver first.
    package var resolverOrderIgnoresOwnKey: Bool {
        get { lock.withLock { _resolverOrderIgnoresOwnKey } }
        set { lock.withLock { _resolverOrderIgnoresOwnKey = newValue } }
    }

    package var vpnDNSOverrideOutcomes: [VPNDNSOverrideOutcome] {
        vpnDNSLock.withLock { _vpnDNSOutcomes }
    }

    package var vpnDNSOverrideArm: VPNDNSOverrideArm? {
        withVPNDNSPublisher { $0.arm }
    }

    package func tickVPNDNSOverride() {
        withVPNDNSPublisher { $0.tick() }
    }

    /// A store notification reaching the helper's loop.
    package func syncVPNDNSOverride() {
        withVPNDNSPublisher { $0.sync() }
    }

    package var dnsRelayOutcomes: [DNSRelayOutcome] {
        vpnDNSLock.withLock { _relayOutcomes }
    }

    package func tickDNSRelay() {
        vpnDNSLock.withLock { if relayKeeper.wantsTicks { relayKeeper.tick() } }
    }

    /// `NOTE_EXIT` for `pid`, the current caller when nil.
    package func ownerExited(_ pid: pid_t? = nil) {
        let pid = pid ?? callerPID
        vpnDNSLock.withLock {
            _exitedPIDs.insert(pid)
            vpnDNSPublisher.ownerExited(pid)
            relayKeeper.ownerExited(pid)
        }
    }

    /// `SIGTERM`: the helper withdraws, then its session ends.
    package func stopHelper() {
        withVPNDNSPublisher { $0.disarm(.helperStopping) }
        killHelper()
    }

    /// A crash or `kill -9`: configd removes the session's key, and the relays go. Nothing answers until `startHelper`.
    package func killHelper() {
        vpnDNSStore.endSession()
        vpnDNSRelay.stop()
        vpnDNSLock.withLock {
            systemRelay.stop()
            vpnDNSPublisher = makeVPNDNSPublisher()
            relayKeeper = makeRelayKeeper()
        }
    }

    /// launchd starting the helper: after a crash, or at boot when `killHelper` and `ownerExited` came before.
    package func startHelper() {
        vpnDNSLock.withLock {
            relayKeeper.resume()
            guard let port = relayKeeper.conduitPort else { return }
            _ = vpnDNSRelay.start(targetPort: port)
            vpnDNSPublisher.relayStarted(caller: relayKeeper.owner)
        }
    }

    @discardableResult
    private func withVPNDNSPublisher<T>(_ body: (VPNDNSOverridePublisher) throws -> T) rethrows -> T {
        try vpnDNSLock.withLock { try body(vpnDNSPublisher) }
    }

    private func makeVPNDNSPublisher() -> VPNDNSOverridePublisher {
        VPNDNSOverridePublisher(
            store: vpnDNSStore,
            relay: vpnDNSRelay,
            report: { [unowned self] outcome in _vpnDNSOutcomes.append(outcome) }
        )
    }

    /// Every caller is a live process until `ownerExited` says otherwise.
    private func makeRelayKeeper() -> DNSRelayKeeper {
        DNSRelayKeeper(
            relay: systemRelay, store: vpnDNSStore, file: relayRecord,
            identify: { [unowned self] pid in
                _exitedPIDs.contains(pid) ? nil : ProcessIdentity(pid: pid, startedSeconds: 1, startedMicroseconds: 0)
            },
            report: { [unowned self] outcome in _relayOutcomes.append(outcome) }
        )
    }

    private func firstResolver() -> FirstResolver {
        if !resolverOrderIgnoresOwnKey, let own = vpnDNSStore.ownKey,
           case .strings(let servers)? = own["ServerAddresses"], case .number(let port)? = own["ServerPort"] {
            return FirstResolver(nameserver: servers.first, port: port)
        }
        return FirstResolver(nameserver: vpnDNSStore.primary.flatMap(vpnDNSStore.serverAddresses)?.first, port: nil)
    }

    package func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        try execute(batch: [PrivilegedBatchStep(operation, values)])
    }

    package func execute(batch: [PrivilegedBatchStep]) throws {
        // Recorded first, and a scripted refusal stops the batch before any of
        // it lands — the helper validates the whole batch up front too.
        try privilege.execute(batch: batch)
        for step in batch {
            try apply(step.operation, step.values)
        }
    }

    private func apply(_ operation: PrivilegedOperation, _ values: [String]) throws {
        switch operation {
        case .compareNetworkSettings:
            throw PrivilegeClientError.executionFailed("Inject FakeNetworkLocationStore for location writes")
        case .applyDNS:
            guard values.count >= 2 else { throw PrivilegeClientError.executionFailed("apply-dns: missing values") }
            let servers = values[1].split(separator: ",").map(String.init)
            var content = servers.map { "nameserver \($0)" }.joined(separator: "\n")
            if values.count >= 3, let port = Int(values[2]), (1...65535).contains(port) {
                content += "\nport \(port)"
            }
            try content.write(to: resolverDirectory.appendingPathComponent(values[0]), atomically: true, encoding: .utf8)
        case .removeDNS:
            guard let domain = values.first, HelperInputValidator.validateDomain(domain) else {
                throw PrivilegeClientError.executionFailed("removeDNS requires a valid domain")
            }
            if unlink(resolverDirectory.appendingPathComponent(domain).path) != 0 {
                let code = errno
                if code != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            }
        case .startDNSRelay:
            guard let start = HelperDNSRelayStart(values: values) else {
                throw PrivilegeClientError.executionFailed("Invalid DNS relay start")
            }
            _ = vpnDNSRelay.start(targetPort: start.port)
            let caller = callerPID
            withVPNDNSPublisher { $0.relayStarted(caller: caller) }
            try vpnDNSLock.withLock { try relayKeeper.start(start, caller: caller) }
        case .stopDNSRelay:
            withVPNDNSPublisher { publisher in
                publisher.disarm(.relayStopped)
                publisher.stopRelay()
            }
            vpnDNSLock.withLock { relayKeeper.stop() }
        case .startTCPRelay, .stopTCPRelay, .ping:
            break
        case .applySystemProxy, .clearSystemProxy, .setProxyBypass, .setAutoproxyURL,
             .disableAutoproxy, .setWebProxyEndpoint, .setAutoproxy, .setDNSServers:
            try applyToService(operation, values)
        }
    }

    private func applyToService(_ operation: PrivilegedOperation, _ values: [String]) throws {
        guard let name = values.first else {
            throw PrivilegeClientError.executionFailed("\(operation.rawValue): no service")
        }
        try lock.withLock {
            guard var service = _services[name] else {
                throw PrivilegeClientError.executionFailed("\(operation.rawValue): unknown service \(name)")
            }
            defer { _services[name] = service }
            let rest = Array(values.dropFirst())
            switch operation {
            case .applySystemProxy:
                guard rest.count >= 2 else { throw PrivilegeClientError.executionFailed("apply-system-proxy: missing host/port") }
                service.webProxy = ProxyEndpoint(enabled: true, host: rest[0], port: rest[1])
                service.secureWebProxy = ProxyEndpoint(enabled: true, host: rest[0], port: rest[1])
            case .clearSystemProxy:
                service.webProxy.enabled = false
                service.secureWebProxy.enabled = false
                service.autoproxyEnabled = false
            case .setProxyBypass:
                service.bypassDomains = rest.count == 1 && HelperInputValidator.isEmptyListSentinel(rest[0]) ? [] : rest
            case .setAutoproxyURL:
                guard let url = rest.first else { throw PrivilegeClientError.executionFailed("set-autoproxy-url: missing url") }
                service.autoproxyURL = url
                service.autoproxyEnabled = true
            case .disableAutoproxy:
                service.autoproxyEnabled = false
            case .setWebProxyEndpoint:
                // [kind, host, port, state]: an empty host leaves the address
                // alone, the `Empty` sentinel clears it. See `ProxyWriteStep`.
                guard rest.count >= 4 else { throw PrivilegeClientError.executionFailed("set-web-proxy-endpoint: missing values") }
                var endpoint = rest[0] == WebProxyKind.secure.rawValue ? service.secureWebProxy : service.webProxy
                if HelperInputValidator.isEmptyListSentinel(rest[1]) {
                    endpoint.host = ""
                    endpoint.port = ""
                } else if !rest[1].isEmpty {
                    endpoint.host = rest[1]
                    endpoint.port = rest[2]
                }
                endpoint.enabled = rest[3] == "on"
                if rest[0] == WebProxyKind.secure.rawValue { service.secureWebProxy = endpoint } else { service.webProxy = endpoint }
            case .setAutoproxy:
                // [url, state]: an empty url writes only the state.
                guard rest.count >= 2 else { throw PrivilegeClientError.executionFailed("set-autoproxy: missing values") }
                if !rest[0].isEmpty { service.autoproxyURL = rest[0] }
                service.autoproxyEnabled = rest[1] == "on"
            case .setDNSServers:
                service.dnsServers = rest.count == 1 && HelperInputValidator.isEmptyListSentinel(rest[0]) ? [] : rest
            default:
                break
            }
        }
    }
}

/// The helper's store session over an in-memory store: the VPN's keys, and one temporary key that dies with the session.
package final class FakeVPNDNSStore: VPNDNSStore, @unchecked Sendable {
    package struct Tunnel: Equatable, Sendable {
        package var dns: [String: VPNDNSValue]?
        package var ipv4: Bool
        package var overridePrimary: Bool

        package init(dns: [String: VPNDNSValue]?, ipv4: Bool = true, overridePrimary: Bool = true) {
            self.dns = dns
            self.ipv4 = ipv4
            self.overridePrimary = overridePrimary
        }
    }

    private let lock = NSLock()
    private var _services: [String: Tunnel] = [:]
    private var _primary: String?
    private var _ownKey: [String: VPNDNSValue]?
    private var _failsRemove = false
    private var _failsPublish = false
    private var _failsRead = false
    private var _failsVPNRead = false
    private var _closeLeavesKey = false
    private var _sessionsClosed = 0
    private var _onChange: (@Sendable () -> Void)?

    package init() {}

    /// Called after each change the client or configd makes, as a store notification reaches the helper.
    package var onChange: (@Sendable () -> Void)? {
        get { lock.withLock { _onChange } }
        set { lock.withLock { _onChange = newValue } }
    }

    private func changed(_ body: () -> Void) {
        let notify = lock.withLock { () -> (@Sendable () -> Void)? in
            body()
            return _onChange
        }
        notify?()
    }

    package func connectFullTunnel(_ service: String, servers: [String], extra: [String: VPNDNSValue] = [:]) {
        var dns = extra
        dns["ServerAddresses"] = .strings(servers)
        changed {
            _services[service] = Tunnel(dns: dns)
            _primary = service
        }
    }

    package func setTunnel(_ service: String, _ tunnel: Tunnel?) {
        changed { _services[service] = tunnel }
    }

    package func tunnel(_ service: String) -> Tunnel? {
        lock.withLock { _services[service] }
    }

    package var primary: String? {
        get { lock.withLock { _primary } }
        set { changed { _primary = newValue } }
    }

    package func clientRewrite(_ service: String, servers: [String]) {
        changed { _services[service]?.dns?["ServerAddresses"] = .strings(servers) }
    }

    package func clientRemove(_ service: String) {
        changed {
            _services[service] = nil
            if _primary == service { _primary = nil }
        }
    }

    /// configd restarting drops every temporary key and tells its watchers.
    package func configdRestart() {
        changed { _ownKey = nil }
    }

    /// The helper's session ending: configd removes its key.
    package func endSession() {
        lock.withLock { _ownKey = nil }
    }

    package var ownKey: [String: VPNDNSValue]? { lock.withLock { _ownKey } }

    package var failsRemove: Bool {
        get { lock.withLock { _failsRemove } }
        set { lock.withLock { _failsRemove = newValue } }
    }

    /// Every read of the own key fails, as `SCDynamicStoreCopyValue` can while configd is busy.
    package var failsRead: Bool {
        get { lock.withLock { _failsRead } }
        set { lock.withLock { _failsRead = newValue } }
    }

    /// Every read of a VPN's DNS key fails, as the own key's can while configd is busy.
    package var failsVPNRead: Bool {
        get { lock.withLock { _failsVPNRead } }
        set { lock.withLock { _failsVPNRead = newValue } }
    }

    package var failsPublish: Bool {
        get { lock.withLock { _failsPublish } }
        set { lock.withLock { _failsPublish = newValue } }
    }

    package var sessionsClosed: Int { lock.withLock { _sessionsClosed } }

    package func serverAddresses(_ service: String) -> [String]? {
        guard case .strings(let servers)? = tunnel(service)?.dns?["ServerAddresses"] else { return nil }
        return servers
    }

    package func dns(service: String) -> VPNDNSRead {
        lock.withLock {
            guard !_failsVPNRead else { return .unreadable("read failed") }
            return _services[service]?.dns.map(VPNDNSRead.value) ?? .absent
        }
    }

    package func overridesPrimary(service: String) -> Bool {
        lock.withLock { _services[service].map { $0.ipv4 && $0.overridePrimary } ?? false }
    }

    package func primaryService() -> String? {
        lock.withLock { _primary }
    }

    package func ownKeyState() -> VPNDNSOwnKeyState {
        lock.withLock {
            guard !_failsRead else { return .unreadable("read failed") }
            return _ownKey == nil ? .absent : .present
        }
    }

    /// As `SCDynamicStoreAddTemporaryValue`: an add over any existing key fails, this session's own included.
    package func publishOwnKey(_ value: [String: VPNDNSValue]) -> VPNDNSPublishResult {
        lock.withLock {
            guard !_failsPublish else { return .failed }
            guard _ownKey == nil else { return .collision }
            _ownKey = value
            return .added
        }
    }

    /// Another session's key at the own key's path.
    package func placeForeignKey(_ value: [String: VPNDNSValue]) {
        lock.withLock { _ownKey = value }
    }

    package func removeOwnKey() -> Bool {
        lock.withLock {
            guard !_failsRemove else { return false }
            _ownKey = nil
            return true
        }
    }

    package func closeSession() {
        lock.withLock {
            _sessionsClosed += 1
            if !_closeLeavesKey { _ownKey = nil }
        }
    }

    /// configd has not yet removed a closed session's key.
    package var closeLeavesKey: Bool {
        get { lock.withLock { _closeLeavesKey } }
        set { lock.withLock { _closeLeavesKey = newValue } }
    }
}

/// The helper's relay record in memory, as its root-only file keeps it.
package final class FakeDNSRelayRecord: DNSRelayRecordStoring, @unchecked Sendable {
    private struct Refused: LocalizedError { var errorDescription: String? { "refused" } }

    private let lock = NSLock()
    private var _stored = DNSRelayStoredRecord.none
    private var _failing = false
    private var _saves = 0

    package init() {}

    package var stored: DNSRelayStoredRecord {
        get { lock.withLock { _stored } }
        set { lock.withLock { _stored = newValue } }
    }

    /// Every write and removal fails.
    package var failing: Bool {
        get { lock.withLock { _failing } }
        set { lock.withLock { _failing = newValue } }
    }

    package var saves: Int { lock.withLock { _saves } }

    package func load() -> DNSRelayStoredRecord { stored }

    package func save(_ record: DNSRelayRecord) throws {
        try lock.withLock {
            guard !_failing else { throw Refused() }
            _stored = .record(record)
            _saves += 1
        }
    }

    package func remove() throws {
        try lock.withLock {
            guard !_failing else { throw Refused() }
            _stored = .none
        }
    }
}

/// The relay on port 53 with its halves, route and target scripted.
package final class FakeSystemDNSRelay: SystemDNSRelaying, @unchecked Sendable {
    package enum Route: Equatable, Sendable {
        case conduit(port: Int)
        case network(conduitPort: Int)
    }

    private struct BindFailed: LocalizedError { var errorDescription: String? { "bind failed" } }

    private let lock = NSLock()
    private var _route: Route?
    private var _udp = false
    private var _tcp = false
    private var _udpBindFails = false
    private var _tcpBindFails = false
    private var _servers: [String] = []
    private var _target: DNSRelayTargetVerdict?
    private var _binds = 0
    private var _socketRenewals = 0

    package init() {}

    package var route: Route? { lock.withLock { _route } }
    package var servers: [String] { lock.withLock { _servers } }
    /// Listeners bound since the start, both halves.
    package var binds: Int { lock.withLock { _binds } }
    package var socketRenewals: Int { lock.withLock { _socketRenewals } }

    package var target: DNSRelayTargetVerdict? {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    package var udpBindFails: Bool {
        get { lock.withLock { _udpBindFails } }
        set { lock.withLock { _udpBindFails = newValue } }
    }

    package var tcpBindFails: Bool {
        get { lock.withLock { _tcpBindFails } }
        set { lock.withLock { _tcpBindFails = newValue } }
    }

    package func killTCP() { lock.withLock { _tcp = false } }
    package func killUDP() { lock.withLock { _udp = false } }

    package func leaveRunning(port: Int) {
        lock.withLock { _route = .conduit(port: port); _udp = true; _tcp = true }
    }

    private func take(_ route: Route) {
        guard _route != route else { return }
        _route = route
        _udp = false
        _tcp = false
    }

    private func bind(_ half: inout Bool, fails: Bool) -> Bool {
        if !half, !fails {
            half = true
            _binds += 1
        }
        return half
    }

    package func serveConduit(port: Int) throws -> String? {
        try lock.withLock {
            take(.conduit(port: port))
            guard bind(&_udp, fails: _udpBindFails) else {
                _route = nil
                _tcp = false
                throw BindFailed()
            }
            return bind(&_tcp, fails: _tcpBindFails) ? nil : "bind failed"
        }
    }

    package func serveNetwork(conduitPort: Int) -> [String] {
        lock.withLock {
            take(.network(conduitPort: conduitPort))
            var failures: [String] = []
            if !bind(&_udp, fails: _udpBindFails) { failures.append("udp: bind failed") }
            if !bind(&_tcp, fails: _tcpBindFails) { failures.append("tcp: bind failed") }
            return failures
        }
    }

    package func setNetworkServers(_ servers: [String]) { lock.withLock { _servers = servers } }
    package func renewServerSockets() { lock.withLock { _socketRenewals += 1 } }
    package func stop() { lock.withLock { _route = nil; _udp = false; _tcp = false } }

    package func isListening(_ transport: DNSFailoverTransport) -> Bool {
        lock.withLock { transport == .udp ? _udp : _tcp }
    }

    package func status() -> DNSRelayStatus {
        lock.withLock {
            guard _udp, let _route else { return .notRunning }
            let port = switch _route { case .conduit(let port), .network(let port): port }
            return .relaying(targetPort: port, target: _target ?? .silent)
        }
    }
}

/// The fake machine also starts the relay and restarts failed halves.
package protocol FakeMachineFailoverRelay: VPNDNSFailoverRelay, Sendable {
    func start(targetPort: Int) -> [String]
    func restartDeadHalves() -> (restarted: Bool, failures: [String])
}

extension DNSFailoverRelay: FakeMachineFailoverRelay {}

/// The failover relay with its halves, mode, servers and probe scripted.
package final class FakeDNSFailoverRelay: FakeMachineFailoverRelay, @unchecked Sendable {
    private let lock = NSLock()
    private var udp = false
    private var tcp = false
    private var _target: Int?
    private var _tcpBindFails = false
    private var _mode: DNSFailoverMode = .conduit
    private var _servers: [String] = []
    private var _verdict: DNSFailoverProbeOutcome = .answered
    private var _tcpVerdict: DNSFailoverProbeOutcome?
    private var _progress: [DNSFailoverTransport: DNSFailoverProgress] = [:]
    private var _probes = 0
    private var _recheck: DNSFailoverProbeOutcome = .silent
    private var _rechecked: [DNSFailoverTransport] = []
    private var _socketRenewals = 0

    package init() {}

    package var socketRenewals: Int { lock.withLock { _socketRenewals } }

    package func renewServerSockets() {
        lock.withLock { _socketRenewals += 1 }
    }

    package var listeningPort: Int? {
        lock.withLock { udp && tcp ? HelperConstants.vpnDNSOverrideRelayPort : nil }
    }

    package var mode: DNSFailoverMode { lock.withLock { _mode } }
    package var servers: [String] { lock.withLock { _servers } }
    package var probes: Int { lock.withLock { _probes } }
    package var running: (udp: Bool, tcp: Bool) { lock.withLock { (udp, tcp) } }

    package var verdict: DNSFailoverProbeOutcome {
        get { lock.withLock { _verdict } }
        set { lock.withLock { _verdict = newValue } }
    }

    /// The TCP half's verdict when it differs from `verdict`.
    package var tcpVerdict: DNSFailoverProbeOutcome? {
        get { lock.withLock { _tcpVerdict } }
        set { lock.withLock { _tcpVerdict = newValue } }
    }

    package var progress: [DNSFailoverTransport: DNSFailoverProgress] {
        get { lock.withLock { _progress } }
        set { lock.withLock { _progress = newValue } }
    }

    package func conduitProgress(_ transport: DNSFailoverTransport) -> DNSFailoverProgress {
        lock.withLock { _progress[transport] ?? .zero }
    }

    package var tcpBindFails: Bool {
        get { lock.withLock { _tcpBindFails } }
        set { lock.withLock { _tcpBindFails = newValue } }
    }

    package func setMode(_ mode: DNSFailoverMode) { lock.withLock { _mode = mode } }

    package func setFailoverServers(_ servers: [String]) {
        let usable = VPNDNSOverrideValidation.failoverServers(servers)
        lock.withLock { _servers = usable }
    }

    /// What asking Conduit again its last unanswered question gets: a forwarder that answers only the probe by default.
    package var recheckVerdict: DNSFailoverProbeOutcome {
        get { lock.withLock { _recheck } }
        set { lock.withLock { _recheck = newValue } }
    }

    package var rechecked: [DNSFailoverTransport] { lock.withLock { _rechecked } }

    package func recheck(_ transport: DNSFailoverTransport) -> DNSFailoverProbeOutcome {
        lock.withLock {
            _rechecked.append(transport)
            return _recheck
        }
    }

    package func probe() -> DNSFailoverProbe {
        lock.withLock {
            guard udp, tcp else { return DNSFailoverProbe(.notRunning) }
            _probes += 1
            return DNSFailoverProbe(udp: _verdict, tcp: _tcpVerdict ?? _verdict)
        }
    }

    package func start(targetPort: Int) -> [String] {
        lock.withLock {
            _target = targetPort
            udp = true
            if !tcp { tcp = !_tcpBindFails }
            return tcp ? [] : ["tcp: bind failed"]
        }
    }

    package func stop() {
        lock.withLock {
            udp = false
            tcp = false
            _target = nil
        }
    }

    package func killTCP() {
        lock.withLock { tcp = false }
    }

    package func restartDeadHalves() -> (restarted: Bool, failures: [String]) {
        guard let target = lock.withLock({ _target }), !(running.udp && running.tcp) else { return (false, []) }
        return (true, start(targetPort: target))
    }
}

/// Resolver #1 as a scripted `scutil --dns` would print it.
package final class FakeResolverOrder: ResolverOrderReading, @unchecked Sendable {
    private let lock = NSLock()
    private var _first: FirstResolver?
    private var _failure: ResolverOrderError?
    private var _reads = 0

    package init(first: FirstResolver? = nil) {
        _first = first
    }

    package var first: FirstResolver? {
        get { lock.withLock { _first } }
        set { lock.withLock { _first = newValue } }
    }

    package var failure: ResolverOrderError? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    package var reads: Int { lock.withLock { _reads } }

    package func firstResolver() -> Result<FirstResolver, ResolverOrderError> {
        lock.withLock {
            _reads += 1
            if let failure = _failure { return .failure(failure) }
            return _first.map { .success($0) } ?? .failure(.noFirstResolver)
        }
    }
}

// MARK: - FakeLoginItems

/// Stands in for `SMAppService`: records each registration change and can
/// refuse them, so a host test can flip launch-at-login without registering
/// the test runner to start at login.
package final class FakeLoginItems: @unchecked Sendable {
    package init() {}

    private let lock = NSLock()
    private var _registrations: [Bool] = []
    private var _fails = false

    /// Every change requested, in order.
    package var registrations: [Bool] { lock.withLock { _registrations } }
    package var isRegistered: Bool { registrations.last ?? false }
    package var fails: Bool {
        get { lock.withLock { _fails } }
        set { lock.withLock { _fails = newValue } }
    }

    package struct Refused: Error {}

    package func setRegistered(_ enabled: Bool) throws {
        let refused: Bool = lock.withLock {
            _registrations.append(enabled)
            return _fails
        }
        if refused { throw Refused() }
    }

    /// A manager wired to this fake, for the host under test.
    package var manager: LoginItemManager {
        LoginItemManager(setRegistered: { [self] enabled in try self.setRegistered(enabled) })
    }
}

// MARK: - FakeHelperLifecycle

/// Stands in for the installed helper's lifecycle: the status the Settings
/// section shows, and install / uninstall, recorded and never reaching
/// `/Library/PrivilegedHelperTools`. Installed by default, so a host over
/// it sees the machine a helper-backed user does.
package final class FakeHelperLifecycle: HelperLifecycleManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: HelperToolPrivilegeClient.Status
    private var _statusReads = 0
    private var _installs = 0
    private var _uninstalls = 0
    private var _fails = false
    private var _callerPolicy: HelperPinOutcome = .enforced
    private var _statusAfterInstall: HelperToolPrivilegeClient.Status = .installed
    private var _observeUninstall: (@Sendable () -> Void)?

    package struct Refused: Error, LocalizedError {
        package var errorDescription: String? { "helper lifecycle refused" }
    }

    /// Runs as an uninstall begins, before it is counted, so a test can read the machine the helper was removed from.
    package var observeUninstall: (@Sendable () -> Void)? {
        get { lock.withLock { _observeUninstall } }
        set { lock.withLock { _observeUninstall = newValue } }
    }

    package init(status: HelperToolPrivilegeClient.Status = .installed) {
        _status = status
    }

    package var status: HelperToolPrivilegeClient.Status {
        get {
            lock.withLock {
                _statusReads += 1
                return _status
            }
        }
        set { lock.withLock { _status = newValue } }
    }

    /// How many times the status was read, so a test can count re-checks.
    package var statusReads: Int { lock.withLock { _statusReads } }

    package var installs: Int { lock.withLock { _installs } }
    package var uninstalls: Int { lock.withLock { _uninstalls } }
    package var fails: Bool {
        get { lock.withLock { _fails } }
        set { lock.withLock { _fails = newValue } }
    }

    /// What the helper reads as once an install succeeds; `busy` stands in
    /// for a new helper whose first ping times out.
    package var statusAfterInstall: HelperToolPrivilegeClient.Status {
        get { lock.withLock { _statusAfterInstall } }
        set { lock.withLock { _statusAfterInstall = newValue } }
    }

    /// What the next install reports, as the installer would have.
    package var callerPolicy: HelperPinOutcome {
        get { lock.withLock { _callerPolicy } }
        set { lock.withLock { _callerPolicy = newValue } }
    }

    package func installHelper() throws -> HelperPinOutcome {
        let (refused, policy): (Bool, HelperPinOutcome) = lock.withLock {
            _installs += 1
            if !_fails { _status = _statusAfterInstall }
            return (_fails, _callerPolicy)
        }
        if refused { throw Refused() }
        return policy
    }

    package func uninstallHelper() throws {
        observeUninstall?()
        let refused: Bool = lock.withLock {
            _uninstalls += 1
            if !_fails { _status = .notInstalled }
            return _fails
        }
        if refused { throw Refused() }
    }
}

// MARK: - FakeKerberosTicketRecovery

/// Never launches a process or reads the user's ticket cache.
package final class FakeKerberosTicketRecovery: KerberosTicketRecovering {
    package init() {}
    package func primeServiceTicket(host: String) throws {
        throw KerberosTicketRecoveryError.executableUnavailable
    }
}

// MARK: - FakeDNSProbe

/// Answers whether a resolver responds on a loopback port without sending a
/// query. The real probe reaches the machine's port 53, where the installed
/// Conduit's relay may answer for a dev instance or a harness.
package final class FakeDNSProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var answering: Set<Int>
    private var timingOut: Set<Int>
    package init(answering: Set<Int> = [], timingOut: Set<Int> = []) {
        self.answering = answering
        self.timingOut = timingOut
    }
    package func setAnswering(_ ports: Set<Int>) { lock.withLock { answering = ports } }
    package func liveness(onPort port: Int) -> LoopbackLiveness {
        lock.withLock { answering.contains(port) ? .live : timingOut.contains(port) ? .inconclusive : .notLive }
    }
}

// MARK: - Credential storage

/// One synthetic generic password. Check the actual Security dictionaries
/// at the storage boundary without retaining a query or logging a value.
final class FakeKeychainItem: @unchecked Sendable {
    private let lock = NSLock()
    private let account: String
    private var value: SecretBytes?
    private var failure: OSStatus?
    private var adds = 0
    private var deletes = 0

    init(account: String) { self.account = account }

    var writeFailure: OSStatus? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }

    var addCount: Int { lock.withLock { adds } }
    var deleteCount: Int { lock.withLock { deletes } }

    private func matches(_ query: NSDictionary) -> Bool {
        query[kSecClass] as? String == kSecClassGenericPassword as String
            && query[kSecAttrService] as? String == "io.github.srps.Conduit"
            && query[kSecAttrAccount] as? String == account
    }

    var items: KeychainStore.Items {
        KeychainStore.Items(
            update: { [self] query, attributes in
                lock.withLock {
                    guard matches(query), (query as NSDictionary).count == 3,
                          (attributes as NSDictionary).count == 1,
                          let bytes = (attributes as NSDictionary)[kSecValueData] as? Data else { return errSecParam }
                    guard value != nil else { return errSecItemNotFound }
                    if let failure { return failure }
                    value = SecretBytes(bytes)
                    return errSecSuccess
                }
            },
            add: { [self] query, _ in
                lock.withLock {
                    adds += 1
                    guard matches(query), (query as NSDictionary)[kSecAttrAccessible] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                          let bytes = (query as NSDictionary)[kSecValueData] as? Data else { return errSecParam }
                    if let failure { return failure }
                    guard value == nil else { return errSecDuplicateItem }
                    value = SecretBytes(bytes)
                    return errSecSuccess
                }
            },
            copyMatching: { [self] query, result in
                lock.withLock {
                    guard matches(query), let value else { return errSecItemNotFound }
                    result?.pointee = value.withUnsafeBytes { Data($0) as CFData }
                    return errSecSuccess
                }
            },
            delete: { [self] query in
                lock.withLock {
                    deletes += 1
                    guard matches(query) else { return errSecParam }
                    value = nil
                    return errSecSuccess
                }
            }
        )
    }
}

/// A `SecretStore` that forgets on exit, for a host whose credential
/// controls must not reach the login Keychain. Counts its reads, and can be
/// told to fail or to take a while, so a test can see how often a caller
/// goes to the store.
package final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: SecretBytes] = [:]
    private var _loads = 0
    private var _existsCalls = 0
    private var _saveFailure: (any Error)?
    private var _existenceFailure: (any Error)?
    private var _loadFailure: (any Error)?
    private var _loadDelay: TimeInterval = 0

    package init() {}

    package var accounts: [String] { lock.withLock { Array(secrets.keys) } }

    /// How many times `load(account:)` has been called.
    package var loads: Int { lock.withLock { _loads } }

    /// How many times `exists(account:)` has been called.
    package var existsCalls: Int { lock.withLock { _existsCalls } }

    package var saveFailure: (any Error)? {
        get { lock.withLock { _saveFailure } }
        set { lock.withLock { _saveFailure = newValue } }
    }

    package var existenceFailure: (any Error)? {
        get { lock.withLock { _existenceFailure } }
        set { lock.withLock { _existenceFailure = newValue } }
    }

    /// Thrown by every `load(account:)` while set.
    package var loadFailure: (any Error)? {
        get { lock.withLock { _loadFailure } }
        set { lock.withLock { _loadFailure = newValue } }
    }

    /// How long each `load(account:)` blocks before answering, as a Keychain
    /// read showing an access prompt would.
    package var loadDelay: TimeInterval {
        get { lock.withLock { _loadDelay } }
        set { lock.withLock { _loadDelay = newValue } }
    }

    package func save(secret: SecretBytes, account: String) throws {
        try lock.withLock {
            if let failure = _saveFailure { throw failure }
            secrets[account] = secret
        }
    }

    private let holdCondition = NSCondition()
    private var _held = false

    /// Makes every `load(account:)` block until `releaseLoads()`, as a read
    /// behind a Keychain prompt nobody answers does.
    package func holdLoads() {
        holdCondition.withLock { _held = true }
    }

    package func releaseLoads() {
        holdCondition.withLock {
            _held = false
            holdCondition.broadcast()
        }
    }

    package func load(account: String) throws -> SecretBytes? {
        let (failure, delay) = lock.withLock { () -> ((any Error)?, TimeInterval) in
            _loads += 1
            return (_loadFailure, _loadDelay)
        }
        holdCondition.withLock {
            while _held { holdCondition.wait() }
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if let failure { throw failure }
        return lock.withLock { secrets[account] }
    }

    package func exists(account: String) throws -> Bool {
        try lock.withLock {
            _existsCalls += 1
            if let failure = _existenceFailure { throw failure }
            return secrets[account] != nil
        }
    }

    package func delete(account: String) throws {
        lock.withLock { _ = secrets.removeValue(forKey: account) }
    }
}

// MARK: - Network locations

package final class InMemoryProxyEndpointWitness: ProxyEndpointWitnessing, @unchecked Sendable {
    package struct Refused: Error {}
    private let lock = NSLock()
    private var state: ProxyEndpointWitnessRead
    private var refusing = false

    package init(_ state: ProxyEndpointWitnessRead = .absent) { self.state = state }
    package var current: ProxyEndpointWitnessRead { lock.withLock { state } }
    package func refuseWrites(_ refuse: Bool) { lock.withLock { refusing = refuse } }

    package func read() -> ProxyEndpointWitnessRead { current }

    package func record(_ endpoint: AdvertisedProxyEndpoint) throws {
        try lock.withLock {
            guard !refusing else { throw Refused() }
            state = .present(endpoint)
        }
    }

    package func retire() throws {
        try lock.withLock {
            guard !refusing else { throw Refused() }
            state = .absent
        }
    }
}

package final class FakeNetworkLocationStore: NetworkLocationStoring, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var state: NetworkLocationSnapshot
    private var failWrites = false
    private var _atLoginwindow = false
    package var atLoginwindow: Bool {
        get { lock.withLock { _atLoginwindow } }
        set { lock.withLock { _atLoginwindow = newValue } }
    }
    private var nextActiveLocation: String?
    package init(snapshot: NetworkLocationSnapshot) { state = snapshot }
    package func snapshot() throws -> NetworkLocationSnapshot { lock.withLock { state } }
    package var activeLocationID: String { lock.withLock { state.activeLocationID } }
    package func edit(_ body: (inout NetworkLocationSnapshot) -> Void) { lock.withLock { body(&state) } }
    package func refuseWrites(_ refuse: Bool) { lock.withLock { failWrites = refuse } }
    private var compareFailuresRemaining = 0
    package var pendingCompareFailures: Int { lock.withLock { compareFailuresRemaining } }
    package func conflictNextWrites(_ count: Int) {
        precondition((0...64).contains(count))
        lock.withLock { compareFailuresRemaining = count }
    }
    package func switchDuringNextWrite(to locationID: String) { lock.withLock { nextActiveLocation = locationID } }
    private var refusedServices: Set<String> = []
    /// Writes to these services fail while others succeed: a partial apply.
    package func refuseWrites(toService serviceID: String, _ refuse: Bool) {
        lock.withLock { if refuse { refusedServices.insert(serviceID) } else { refusedServices.remove(serviceID) } }
    }
    private var nextWrite: (@Sendable () -> Void)?
    package func beforeNextWrite(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { nextWrite = action }
    }

    private var _committedWrites = 0
    package var committedWrites: Int { lock.withLock { _committedWrites } }
    package func compareAndWrite(_ request: NetworkSettingsRequest) throws {
        try request.validate()
        let action = lock.withLock {
            defer { nextWrite = nil }
            return nextWrite
        }
        action?()
        try lock.withLock {
            if let nextActiveLocation { state.activeLocationID = nextActiveLocation; self.nextActiveLocation = nil }
            guard !failWrites, !refusedServices.contains(request.serviceID) else { throw NetworkSettingsError.unavailable }
            if compareFailuresRemaining > 0 {
                compareFailuresRemaining -= 1
                throw NetworkSettingsError.changed
            }
            if _atLoginwindow && !request.isCleanup { throw PrivilegeClientError.refused(.noConsoleUser, "No console user") }
            guard !request.requireActive || state.activeLocationID == request.locationID,
                  let index = state.services.firstIndex(where: {
                      $0.locationID == request.locationID && $0.serviceID == request.serviceID
                  }) else { throw NetworkSettingsError.changed }
            let current = request.kind == .proxies ? state.services[index].proxies : state.services[index].dns
            guard current == request.expected else { throw NetworkSettingsError.changed }
            if request.kind == .proxies { state.services[index].proxies = request.replacement }
            else { state.services[index].dns = request.replacement }
            _committedWrites += 1
        }
    }
}

package final class FakeNetworkLocationObserver: NetworkLocationObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Result<String, NetworkSettingsError>) -> Void)?
    private var settingsCallback: (@Sendable () -> Void)?
    private var store: FakeNetworkLocationStore?
    package init() {}
    package func reportsActiveLocation(of store: FakeNetworkLocationStore?) { lock.withLock { self.store = store } }
    /// As `NetworkLocationMonitor`: a start while observing changes nothing and reports nothing.
    package func start(onChange: @escaping @Sendable (Result<String, NetworkSettingsError>) -> Void,
                       onSettingsChange: @escaping @Sendable () -> Void) {
        let initial = lock.withLock { () -> String? in
            guard callback == nil else { return nil }
            callback = onChange
            settingsCallback = onSettingsChange
            return store?.activeLocationID
        }
        if let initial { onChange(.success(initial)) }
    }
    package func stop() { lock.withLock { callback = nil; settingsCallback = nil } }
    package func emit(_ locationID: String) { lock.withLock { callback }?(.success(locationID)) }
    package func emitSettingsChange() { lock.withLock { settingsCallback }?() }
    package func pendingSettingsDelivery() -> (@Sendable () -> Void)? { lock.withLock { settingsCallback } }
    /// Models a callback already in flight when observation is stopped.
    package func pendingDelivery(_ locationID: String) -> (@Sendable () -> Void)? {
        guard let callback = lock.withLock({ callback }) else { return nil }
        return { callback(.success(locationID)) }
    }
}

/// A wake source a test or simulator fires. It counts its starts and stops, so a check sees when observation began and ended.
package final class FakeSystemWakeObserver: SystemWakeObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?
    private var starts = 0
    private var stops = 0
    package init() {}
    package func start(onWake: @escaping @Sendable () -> Void) { lock.withLock { callback = onWake; starts += 1 } }
    package func stop() { lock.withLock { callback = nil; stops += 1 } }
    package var isObserving: Bool { lock.withLock { callback != nil } }
    package var startCount: Int { lock.withLock { starts } }
    package var stopCount: Int { lock.withLock { stops } }
    /// A wake while observing; nothing after `stop`.
    package func emitWake() { lock.withLock { callback }?() }
    /// Models a wake notification already in flight when observation is stopped.
    package func pendingWake() -> (@Sendable () -> Void)? { lock.withLock { callback } }
}

/// The error an explicit fake throws for an effect its scenario did not plan (decision 0033). A simulator
/// or test that reaches one has an unplanned effect, which is a failure, not a silent default. The effect names
/// the kind of work only, never a URL or a payload.
package struct UnplannedFakeEffect: Error, Equatable, CustomStringConvertible {
    package let effect: String
    package var description: String { "unplanned fake effect: \(effect)" }

    package init(effect: String) {
        self.effect = effect
    }
}

/// Answers "is a listener serving this loopback port?" from a fixed set, so a host or simulator never connects to the machine's own ports.
package final class FakeLoopbackPortProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let served: Set<Int>
    private let timingOut: Set<Int>
    private var last: Int?

    package init(served: Set<Int> = [], timingOut: Set<Int> = []) {
        self.served = served
        self.timingOut = timingOut
    }

    /// The port of the most recent question.
    package var lastAsked: Int? { lock.withLock { last } }

    package func liveness(port: Int) -> LoopbackLiveness {
        lock.withLock {
            last = port
        }
        return served.contains(port) ? .live : timingOut.contains(port) ? .inconclusive : .notLive
    }
}

// MARK: - First-run setup checks

/// Answers the setup's ticket check without running `klist` or reading the ticket cache.
package final class FakeKerberosTicketCheck: KerberosTicketChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: KerberosTicketStatus

    package init(status: KerberosTicketStatus = .absent) {
        _status = status
    }

    package var status: KerberosTicketStatus {
        get { lock.withLock { _status } }
        set { lock.withLock { _status = newValue } }
    }

    package func ticketStatus() -> KerberosTicketStatus { status }
}

/// Answers the setup's port check from a table: a port it names is in use by that holder (nil for an unnamed one), a port in
/// `inconclusive` gives no answer, and every other port is free. Nothing is dialled.
package final class FakeLocalPortInspector: LocalPortInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _held: [Int: String?]
    private var _inconclusive: Set<Int>
    private var asked: [Int] = []

    package init(held: [Int: String?] = [:], inconclusive: Set<Int> = []) {
        _held = held
        _inconclusive = inconclusive
    }

    package var held: [Int: String?] {
        get { lock.withLock { _held } }
        set { lock.withLock { _held = newValue } }
    }

    /// Every port asked about, in order.
    package var inspected: [Int] { lock.withLock { asked } }

    package func inspect(port: Int) -> LocalPortReport {
        lock.withLock {
            asked.append(port)
            if let holder = _held[port] { return .inUse(holder: holder) }
            return _inconclusive.contains(port) ? .inconclusive : .free
        }
    }
}

/// Answers the setup's test fetch with a scripted outcome, and keeps each request, so no request leaves the process.
package final class FakeProxiedFetchProbe: ProxiedFetchProbing, @unchecked Sendable {
    package struct Request: Equatable, Sendable {
        package let url: URL
        package let proxyHost: String
        package let proxyPort: Int
    }

    private let lock = NSLock()
    private var _outcome: ProxiedFetchOutcome
    private var _requests: [Request] = []

    package init(outcome: ProxiedFetchOutcome = .response(status: 200)) {
        _outcome = outcome
    }

    package var outcome: ProxiedFetchOutcome {
        get { lock.withLock { _outcome } }
        set { lock.withLock { _outcome = newValue } }
    }

    package var requests: [Request] { lock.withLock { _requests } }

    package func fetch(
        _ url: URL, proxyHost: String, proxyPort: Int, report: @escaping @Sendable (RuntimeEvent) -> Void
    ) async -> ProxiedFetchOutcome {
        lock.withLock {
            _requests.append(Request(url: url, proxyHost: proxyHost, proxyPort: proxyPort))
            return _outcome
        }
    }
}

/// Names no holder for a port. It counts the lookups and keeps the last one, so a host or simulator never runs the
/// platform's process lookup, and a test sees how often a bind failure asked.
package final class FakeListenerPortHolderProbe: ListenerPortHolderProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var last: String?

    package init() {}

    /// How many lookups were made.
    package var lookupCount: Int { lock.withLock { count } }

    /// The `host:port` of the most recent lookup.
    package var lastLookup: String? { lock.withLock { last } }

    package func describeHolder(host: String, port: Int) -> String? {
        lock.withLock {
            count += 1
            last = "\(host):\(port)"
        }
        return nil
    }
}

/// A PAC evaluator that fetches and evaluates nothing. It counts each fetch and fails it, so no host or simulator
/// reaches a PAC URL on the network. A scenario that plans PAC work scripts its own.
package final class FakePacEvaluator: PacEvaluator, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    package init() {}

    /// How many fetches were attempted.
    package var fetchCount: Int { lock.withLock { count } }

    package func fetchPAC(from urlString: String) async throws -> String {
        lock.withLock { count += 1 }
        throw UnplannedFakeEffect(effect: "PAC fetch")
    }

    package func makeEvaluator(pacScript: String) throws -> any PacScriptEvaluating {
        throw UnplannedFakeEffect(effect: "PAC evaluation")
    }

    package func routeChain(for entries: [String]) -> PACChain {
        PACChain.classify(entries) { _ in nil }
    }
}

/// A PAC evaluator whose first fetch is held until `release()`. A start awaits that fetch before its listener binds, so a scenario can
/// admit a stop in that window. Every later fetch, and a first fetch that arrives after the release, returns at once. Each fetch answers
/// a DIRECT-only script, evaluated without a PAC engine, so nothing reaches the network. At most one fetch waits.
///
/// The PAC engine coalesces refreshes, so a second start joins the held fetch: a caller never awaits it before the release. A caller
/// releases on every path, its failure paths included, before it awaits the tasks it owns.
package final class HeldPACFetch: PacEvaluator, @unchecked Sendable {
    private struct DirectOnly: PacScriptEvaluating {
        func resolveProxyChain(for url: URL) throws -> [String] { ["DIRECT"] }
    }

    private let lock = NSLock()
    private var reached = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?

    package init() {}

    /// Whether the first fetch has arrived.
    package var isHeld: Bool { lock.withLock { reached } }

    /// Lets the held fetch, and every later one, through. Idempotent.
    package func release() {
        let resumed = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiter = nil }
            return waiter
        }
        resumed?.resume()
    }

    package func fetchPAC(from urlString: String) async throws -> String {
        await withCheckedContinuation { continuation in
            let proceed = lock.withLock { () -> Bool in
                if reached || released {
                    reached = true
                    return true
                }
                reached = true
                waiter = continuation
                return false
            }
            if proceed { continuation.resume() }
        }
        return "function FindProxyForURL(url, host) { return \"DIRECT\"; }"
    }

    package func makeEvaluator(pacScript: String) throws -> any PacScriptEvaluating { DirectOnly() }

    package func routeChain(for entries: [String]) -> PACChain {
        PACChain.classify(entries) { _ in nil }
    }
}

/// Test/sim injection point for `NetworkMonitor`. `emit(_:)` delivers a
/// synthetic path report only between `start()` and `stop()`, as the
/// production observer gates its callbacks. The callback runs on the caller's
/// thread. A delivery already selected when `stop()` runs still completes
/// after it, as a callback already claimed on `NetworkMonitor`'s queue does
/// in production; `stop()` does not wait for it, so the host must
/// gate such a report on its own state.
package final class FakeNetworkPathObserver: NetworkPathObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (NetworkPathState) -> Void)?
    private var started = false
    package init() {}

    package func setOnChange(_ onChange: @Sendable @escaping (NetworkPathState) -> Void) {
        lock.withLock { callback = onChange }
    }

    package func start() { lock.withLock { started = true } }

    package func stop() { lock.withLock { started = false } }

    /// Whether `start()` has been called since the last `stop()`.
    package var isObserving: Bool { lock.withLock { started } }

    package func emit(_ state: NetworkPathState) {
        let delivery = lock.withLock { started ? callback : nil }
        delivery?(state)
    }
}

/// Stands in for `StoreObserverClock.continuous`. Time moves only when a test
/// moves it, and a sleep is held until the test fires it.
///
/// One sleep may be pending at a time, as a store observer holds one wake-up.
/// Another sleep while one is pending throws at once and is counted in
/// `overlappingSleeps`. A cancelled sleep throws and frees the slot. Every
/// wait a test makes here is bounded.
package final class FakeStoreObserverClock: @unchecked Sendable {
    package struct Sleep: Equatable, Sendable {
        package let seconds: TimeInterval
        package let tolerance: TimeInterval
    }

    package struct Overlap: Error {}

    private struct Pending {
        let id: UInt64
        let sleep: Sleep
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let condition = NSCondition()
    private var current: TimeInterval = 0
    private var pending: Pending?
    private var nextID: UInt64 = 0
    private var overlaps = 0

    package init() {}

    package var clock: StoreObserverClock {
        StoreObserverClock(now: { [self] in now }, sleep: { [self] in try await sleep($0, $1) })
    }

    package var now: TimeInterval { condition.withLock { current } }

    package var overlappingSleeps: Int { condition.withLock { overlaps } }

    /// The sleep pending now, if any.
    package var pendingSleep: Sleep? { condition.withLock { pending?.sleep } }

    /// Waits up to `timeout` seconds for a pending sleep that `matching`
    /// accepts, and returns it.
    package func awaitSleep(timeout: TimeInterval = 5, matching: (Sleep) -> Bool = { _ in true }) -> Sleep? {
        let limit = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while !(pending.map { matching($0.sleep) } ?? false), condition.wait(until: limit) {}
        return pending.map(\.sleep).flatMap { matching($0) ? $0 : nil }
    }

    /// Waits up to `timeout` seconds for no sleep to be pending. False when
    /// one still is.
    package func awaitNoSleep(timeout: TimeInterval = 5) -> Bool {
        let limit = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while pending != nil, condition.wait(until: limit) {}
        return pending == nil
    }

    /// Moves the clock by `seconds` without ending a sleep.
    package func advance(by seconds: TimeInterval) {
        condition.withLock { current += seconds }
    }

    /// Moves the clock to the end of the pending sleep and lets it return.
    /// Returns the sleep, or nil when none was pending.
    @discardableResult
    package func fire() -> Sleep? {
        let fired = condition.withLock { () -> Pending? in
            defer { pending = nil }
            if let pending { current += pending.sleep.seconds }
            condition.broadcast()
            return pending
        }
        fired?.continuation.resume()
        return fired?.sleep
    }

    private func sleep(_ seconds: TimeInterval, _ tolerance: TimeInterval) async throws {
        let id = condition.withLock { () -> UInt64 in
            nextID &+= 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                condition.lock()
                defer { condition.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if pending != nil {
                    overlaps += 1
                    continuation.resume(throwing: Overlap())
                } else {
                    pending = Pending(id: id, sleep: Sleep(seconds: seconds, tolerance: tolerance), continuation: continuation)
                    condition.broadcast()
                }
            }
        } onCancel: {
            let cancelled = condition.withLock { () -> Pending? in
                guard let pending, pending.id == id else { return nil }
                defer { self.pending = nil }
                condition.broadcast()
                return pending
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// `PushedResolverMonitor.Calls` over a real store session that never
/// notifies, with every read answered from `keys`. Create, subscribe and read
/// each fail their first `…Failures` times, so the monitor's retries can be
/// counted without the machine's own store changes reaching them.
package final class ScriptedPushedResolverStore: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: NSDictionary
    private var createFailures: Int
    private var subscribeFailures: Int
    private var readFailures: Int
    private var createCount = 0
    private var readCount = 0

    package init(keys: [String: Any], createFailures: Int = 0, subscribeFailures: Int = 0, readFailures: Int = 0) {
        self.keys = keys as NSDictionary
        self.createFailures = createFailures
        self.subscribeFailures = subscribeFailures
        self.readFailures = readFailures
    }

    /// Sessions the monitor asked for, failed ones included.
    package var creates: Int { lock.withLock { createCount } }

    /// Reads the monitor made, failed ones included.
    package var reads: Int { lock.withLock { readCount } }

    /// Replaces what the next read returns, with no notification: the session
    /// watches a key nothing writes.
    package func replace(_ keys: [String: Any]) {
        lock.withLock { self.keys = keys as NSDictionary }
    }

    package var calls: PushedResolverMonitor.Calls {
        var calls = PushedResolverMonitor.Calls()
        calls.create = { [self] name, callback, context in
            lock.withLock { createCount += 1 }
            return fails(\.createFailures) ? nil : SCDynamicStoreCreate(kCFAllocatorDefault, name, callback, &context)
        }
        calls.setNotificationKeys = { [self] store, _ in
            // A key nothing writes.
            !fails(\.subscribeFailures)
                && SCDynamicStoreSetNotificationKeys(store, ["State:/Conduit/Scripted/Never"] as CFArray, nil)
        }
        calls.copyMultiple = { [self] _, _ in
            guard !fails(\.readFailures) else {
                lock.withLock { readCount += 1 }
                return nil
            }
            let current: NSDictionary = lock.withLock {
                readCount += 1
                return keys
            }
            return current as CFDictionary
        }
        return calls
    }

    private func fails(_ remaining: ReferenceWritableKeyPath<ScriptedPushedResolverStore, Int>) -> Bool {
        lock.withLock {
            guard self[keyPath: remaining] > 0 else { return false }
            self[keyPath: remaining] -= 1
            return true
        }
    }
}

/// Stands in for `PushedResolverMonitor`. `primedReading`, when set, is
/// delivered on each stopped-to-started transition, as the monitor reports
/// its first read; `emit` delivers only between `start()` and `stop()`, and so
/// does `requestReconcile`, which delivers `reconciledReading`. They run the
/// callback on the calling thread. Each is one read: it is numbered
/// (`readsBegun`) and reported to `onRead` after its delivery. With
/// `holdsRequestedReads`, a request's read waits for `completeHeldRead`.
/// Mirrors `FakeVPNStatusObserver`.
package final class FakePushedResolverObserver: PushedResolverObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (PushedResolverReading) -> Void)?
    private var readCallback: (@Sendable (UInt64) -> Void)?
    private var reads: UInt64 = 0
    private var delivered: UInt64 = 0
    /// Bumped by each stop, so a read of an earlier session delivers nothing.
    private var sessions: UInt64 = 0
    private let deliveryLock = NSLock()
    private var holdsRequests = false
    private var heldRequest = false
    private var started = false
    private var starts = 0
    private var primed: PushedResolverReading?
    private var reconciled: PushedResolverReading?
    private var requests: (count: Int, last: VPNReconcileReason?) = (0, nil)

    package init() {}

    /// Stopped-to-started transitions so far.
    package var startCount: Int { lock.withLock { starts } }

    package var primedReading: PushedResolverReading? {
        get { lock.withLock { primed } }
        set { lock.withLock { primed = newValue } }
    }

    /// Whether `start()` has been called since the last `stop()`.
    package var isObserving: Bool { lock.withLock { started } }

    /// The store as a requested read finds it, a change no notification
    /// reported. `nil`, the default, delivers nothing.
    package var reconciledReading: PushedResolverReading? {
        get { lock.withLock { reconciled } }
        set { lock.withLock { reconciled = newValue } }
    }

    /// How many `requestReconcile` calls came while started, and the last one's reason.
    package var reconcileRequests: (count: Int, last: VPNReconcileReason?) { lock.withLock { requests } }

    package func setOnChange(_ onChange: @Sendable @escaping (PushedResolverReading) -> Void) {
        lock.withLock { callback = onChange }
    }

    package func setOnEvent(_ onEvent: @Sendable @escaping (RuntimeEvent, LogLevel) -> Void) {}

    package var readsBegun: UInt64 { lock.withLock { reads } }

    package func setOnRead(_ onRead: @Sendable @escaping (UInt64) -> Void) {
        lock.withLock { readCallback = onRead }
    }

    /// Requests are counted, and their read waits for `completeHeldRead`. Requests while one waits share it.
    package var holdsRequestedReads: Bool {
        get { lock.withLock { holdsRequests } }
        set { lock.withLock { holdsRequests = newValue } }
    }

    /// Whether a requested read is waiting for `completeHeldRead`.
    package var hasHeldRead: Bool { lock.withLock { heldRequest } }

    package func requestReconcile(_ reason: VPNReconcileReason) {
        let read = lock.withLock { () -> (() -> Void)? in
            guard started else { return nil }
            requests = (requests.count + 1, reason)
            if holdsRequests {
                heldRequest = true
                return nil
            }
            return beginRead(reconciled)
        }
        read?()
    }

    /// Runs the held request's read now, finding the store as `reading` says (`nil` delivers nothing). Does nothing when
    /// no read is held or the observer stopped.
    package func completeHeldRead(_ reading: PushedResolverReading?) {
        let read = lock.withLock { () -> (() -> Void)? in
            guard heldRequest, started else { return nil }
            heldRequest = false
            return beginRead(reading)
        }
        read?()
    }

    package func start() {
        let read = lock.withLock { () -> (() -> Void)? in
            defer { started = true }
            guard !started else { return nil }
            starts += 1
            return beginRead(primed)
        }
        read?()
    }

    package func stop() {
        lock.withLock {
            started = false
            heldRequest = false
            sessions &+= 1
        }
    }

    package func emit(_ reading: PushedResolverReading) {
        let read = lock.withLock { started ? beginRead(reading) : nil }
        read?()
    }

    /// Numbers a read and returns its delivery, to run outside the lock. Call with the lock held. Deliveries run one at a
    /// time in number order, as the monitor's queue runs them, and one a stop overtook delivers nothing.
    private func beginRead(_ reading: PushedResolverReading?) -> () -> Void {
        reads &+= 1
        let number = reads, session = sessions
        return { [self] in
            deliveryLock.withLock {
                guard lock.withLock({ started && sessions == session && number > delivered }) else { return }
                lock.withLock { delivered = number }
                let (callback, readCallback) = lock.withLock { (self.callback, self.readCallback) }
                if let reading { callback?(reading) }
                readCallback?(number)
            }
        }
    }
}

/// Stands in for `SystemTunnelStore`. It holds store keys, and `read()`
/// parses all of them every time, as the real store is read.
///
/// A change to a key matching `TunnelSnapshot.keyPatterns` marks every
/// subscription made before it. A marked subscription has one signal on its
/// way and no more, however many changes follow before that signal runs, as
/// configd coalesces them: at most one callback per subscription is ever
/// queued. A change to any other key, or one that leaves a key as it was,
/// marks nothing. The signal says nothing about which key moved.
///
/// `notifications` decides what a mark does: `.delivered` queues the signal,
/// `.held` keeps the mark on those subscriptions until `deliverHeld()`, and
/// `.dropped` loses it. A subscription made after a change never hears of
/// it, held or not.
///
/// Cancelling takes the mark away, so a signal queued and not yet run does
/// nothing. `signalsQueuedBeforeCancelStillRun` turns that off.
///
/// A subscription released uncancelled ends as a cancel would end it, hands
/// that result to its `onUncancelledRelease`, and then traps in a debug
/// build, as `SystemTunnelStore`'s does. `trapsOnUncancelledRelease` turns
/// the trap off.
package final class FakeTunnelStore: TunnelStoreReading, @unchecked Sendable {
    package enum Notifications: Sendable {
        case delivered
        case held
        case dropped
    }

    private struct Subscriber {
        let queue: DispatchQueue
        let onChange: @Sendable () -> Void
        /// A signal is queued and has not run.
        var queued = false
        /// A change happened while `.held` and waits for `deliverHeld()`.
        var held = false
    }

    private static let subscribedKeys = TunnelSnapshot.keyPatterns.map { pattern in
        // The patterns are constants of this module.
        try! NSRegularExpression(pattern: "^(?:\(pattern))$")
    }

    private let lock = NSLock()
    private var keys: [String: [String: Any]] = [:]
    private var subscribers: [Int: Subscriber] = [:]
    private var nextSubscriber = 0
    private var mode = Notifications.delivered
    private var lateSignals = false
    private var failsRead: TunnelReading.Failure?
    private var failsSubscribe: TunnelReading.Failure?
    private var failsCancel: TunnelReading.Failure?
    private var trapsOnRelease = true
    private var reads = 0

    package init() {}

    /// `read()` calls so far, failed ones included.
    package var readCount: Int { lock.withLock { reads } }

    package var notifications: Notifications {
        get { lock.withLock { mode } }
        set { lock.withLock { mode = newValue } }
    }

    /// Off by default. While on, a signal already queued when its
    /// subscription is cancelled still calls `onChange`, once, after the
    /// cancel returned. `SCDynamicStore` does not say that a detached queue
    /// has no callback left on it, so a subscriber has to survive this; a
    /// test turns it on to prove that a restarted subscriber ignores the
    /// earlier session's call.
    package var signalsQueuedBeforeCancelStillRun: Bool {
        get { lock.withLock { lateSignals } }
        set { lock.withLock { lateSignals = newValue } }
    }

    /// While set, `read()` returns this failure.
    package var readFailure: TunnelReading.Failure? {
        get { lock.withLock { failsRead } }
        set { lock.withLock { failsRead = newValue } }
    }

    /// While set, `subscribe` returns this failure and adds no subscriber.
    package var subscribeFailure: TunnelReading.Failure? {
        get { lock.withLock { failsSubscribe } }
        set { lock.withLock { failsSubscribe = newValue } }
    }

    /// On by default. A test of what a subscriber does when its subscription
    /// is released uncancelled turns the debug trap off.
    package var trapsOnUncancelledRelease: Bool {
        get { lock.withLock { trapsOnRelease } }
        set { lock.withLock { trapsOnRelease = newValue } }
    }

    /// While set, a first `cancel()` ends the subscription and returns this
    /// failure, and so does the release of one never cancelled.
    package var cancelFailure: TunnelReading.Failure? {
        get { lock.withLock { failsCancel } }
        set { lock.withLock { failsCancel = newValue } }
    }

    /// Subscriptions made and not yet cancelled.
    package var subscriptionCount: Int { lock.withLock { subscribers.count } }

    /// Setting a key to the value it has changes nothing and signals nothing.
    package func set(_ key: String, _ value: [String: Any]) {
        change { put(value, at: key) }
    }

    /// Removing a key the store does not hold changes nothing and signals
    /// nothing.
    package func remove(_ key: String) {
        change { put(nil, at: key) }
    }

    /// Sets or removes a tunnel's two interface keys in one change. `nil`
    /// removes the key; an empty list keeps it with no addresses.
    package func setInterface(_ interface: String, ipv4: [String]?, ipv6: [String]?) {
        setAll([
            "State:/Network/Interface/\(interface)/IPv4": ipv4.map { ["Addresses": $0] },
            "State:/Network/Interface/\(interface)/IPv6": ipv6.map { ["Addresses": $0] },
        ])
    }

    /// Sets or removes several keys in one change, as one store transaction
    /// does: a subscriber is signalled once and reads them all moved.
    package func setAll(_ values: [String: [String: Any]?]) {
        change {
            // Every key is written, so `contains` must not stop at the first.
            values.map { put($0.value, at: $0.key) }.contains(true)
        }
    }

    /// Queues the signal for every subscription holding a change made while
    /// `.held`. Does nothing for the others.
    package func deliverHeld() {
        let signals = lock.withLock {
            subscribers.keys.sorted().compactMap { id -> (() -> Void)? in
                guard subscribers[id]!.held else { return nil }
                subscribers[id]!.held = false
                return queueSignal(id)
            }
        }
        signals.forEach { $0() }
    }

    package func read() -> TunnelReading {
        lock.withLock {
            reads += 1
            if let failsRead { return .failed(failsRead) }
            return .snapshot(TunnelSnapshot.parse(store: keys))
        }
    }

    package func subscribe(
        queue: DispatchQueue,
        onChange: @escaping @Sendable () -> Void,
        onUncancelledRelease: @escaping @Sendable (Result<Void, TunnelReading.Failure>) -> Void
    ) -> Result<any TunnelStoreSubscription, TunnelReading.Failure> {
        lock.withLock {
            if let failsSubscribe { return .failure(failsSubscribe) }
            nextSubscriber += 1
            subscribers[nextSubscriber] = Subscriber(queue: queue, onChange: onChange)
            return .success(Subscription(store: self, id: nextSubscriber, onUncancelledRelease: onUncancelledRelease))
        }
    }

    /// Writes one key under the lock. Returns whether a subscribed key
    /// changed.
    private func put(_ value: [String: Any]?, at key: String) -> Bool {
        let old = keys[key]
        guard (old as NSDictionary?) != (value as NSDictionary?) else { return false }
        keys[key] = value
        let whole = NSRange(key.startIndex..., in: key)
        return Self.subscribedKeys.contains { $0.firstMatch(in: key, range: whole) != nil }
    }

    /// `mutate` runs under the lock and returns whether a subscribed key
    /// changed.
    private func change(_ mutate: () -> Bool) {
        let signals = lock.withLock { () -> [() -> Void] in
            guard mutate() else { return [] }
            switch mode {
            case .delivered:
                return subscribers.keys.sorted().compactMap(queueSignal)
            case .held:
                for id in subscribers.keys { subscribers[id]!.held = true }
            case .dropped:
                break
            }
            return []
        }
        signals.forEach { $0() }
    }

    /// Marks the subscription under the lock and returns the dispatch to run
    /// outside it, or nil when a signal is already queued.
    private func queueSignal(_ id: Int) -> (() -> Void)? {
        guard let subscriber = subscribers[id], !subscriber.queued else { return nil }
        subscribers[id]!.queued = true
        return { [self] in
            subscriber.queue.async {
                let deliver = self.lock.withLock { () -> Bool in
                    guard self.subscribers[id] != nil else { return self.lateSignals }
                    self.subscribers[id]!.queued = false
                    return true
                }
                if deliver { subscriber.onChange() }
            }
        }
    }

    /// Ends the subscription and returns how the detach went and whether a
    /// release that had to make it traps, or nil when it had already ended.
    private func end(_ id: Int) -> (detach: Result<Void, TunnelReading.Failure>, traps: Bool)? {
        lock.withLock {
            guard subscribers.removeValue(forKey: id) != nil else { return nil }
            return (failsCancel.map { .failure($0) } ?? .success(()), trapsOnRelease)
        }
    }

    private final class Subscription: TunnelStoreSubscription, @unchecked Sendable {
        private let store: FakeTunnelStore
        private let id: Int
        private let onUncancelledRelease: @Sendable (Result<Void, TunnelReading.Failure>) -> Void

        init(
            store: FakeTunnelStore, id: Int,
            onUncancelledRelease: @escaping @Sendable (Result<Void, TunnelReading.Failure>) -> Void
        ) {
            self.store = store
            self.id = id
            self.onUncancelledRelease = onUncancelledRelease
        }

        deinit {
            guard let ended = store.end(id) else { return }
            onUncancelledRelease(ended.detach)
            if ended.traps { assertionFailure("cancel a store subscription before releasing it") }
        }

        func cancel() -> Result<Void, TunnelReading.Failure> { store.end(id)?.detach ?? .success(()) }
    }
}

// MARK: - Updates

/// Stands in for the nested updater: records each start, can refuse them,
/// and never launches a process, so a `--dev` instance or a test host cannot
/// start the installed app's updater.
package final class FakeUpdaterLauncher: UpdaterLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var _starts: [UpdaterContract.LaunchMode] = []
    private var _failure: String?

    package init() {}

    /// Every start requested, in order.
    package var starts: [UpdaterContract.LaunchMode] { lock.withLock { _starts } }
    /// When set, starts fail with this reason.
    package var failure: String? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }
    package func start(_ mode: UpdaterContract.LaunchMode) async throws {
        let failure: String? = lock.withLock {
            _starts.append(mode)
            return _failure
        }
        if let failure { throw UpdaterLaunchError(failure) }
    }
}

/// Stands in for the distributed-notification channel: `deliver` runs a
/// userInfo through the same contract parsing as production, so tests can
/// send well-formed, malformed and other-host reports.
@MainActor
package final class FakeUpdateReports: UpdateReportSource {
    private var handler: (@MainActor (Result<UpdaterContract.ParsedReport, UpdaterContract.Rejection>) -> Void)?
    private var hostPath = ""

    package init() {}

    package var isSubscribed: Bool { handler != nil }

    package func subscribe(
        hostIdentifier: String,
        hostPath: String,
        _ handler: @escaping @MainActor (Result<UpdaterContract.ParsedReport, UpdaterContract.Rejection>) -> Void
    ) {
        self.hostPath = hostPath
        self.handler = handler
    }

    package func cancel() {
        handler = nil
    }

    package func deliver(_ userInfo: [AnyHashable: Any]?) {
        handler?(UpdaterContract.parseReport(userInfo, hostPath: hostPath))
    }
}

// MARK: - State root and writer lease

/// A scripted directory tree for `StateRootLayout`, built per test. Entries are
/// keyed by absolute path, a symbolic link resolves through one table (a link
/// to a link is not modelled), and any path can be made to fail with an errno.
///
/// Each entry has an inode, and `addHardLink` shares one. Lookups fold case unless
/// the volume is scripted as case-sensitive, with the same folding the layout uses,
/// so final sigma, long s and micro sign are one name. A volume scripted as unknown
/// (nil) folds case and answers nil to the case query, so the layout must refuse
/// rather than assume either answer.
package final class FakeStateRootFileSystem: StateRootFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private let caseSensitiveNames: Bool?
    private var entries: [String: StateRootEntryKind] = [:]
    private var links: [String: String] = [:]
    private var inodes: [String: UInt64] = [:]
    private var nextInode: UInt64 = 1
    private var failures: [String: Int32] = [:]
    private var caseQueryFailure: Int32?

    /// - Parameter caseSensitiveNames: the volume's answer to the case query. Nil
    ///   is an unknown volume.
    package init(caseSensitiveNames: Bool? = true) {
        self.caseSensitiveNames = caseSensitiveNames
    }

    /// The key a path is stored under. A volume that does not distinguish case
    /// stores every spelling of a name under one key.
    private func key(_ path: String) -> String {
        caseSensitiveNames == true
            ? path
            : path.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Caller holds `lock`. Gives the entry `inode`, or a fresh one.
    private func store(_ kind: StateRootEntryKind, at path: String, inode: UInt64? = nil) {
        let name = key(path)
        entries[name] = kind
        if let inode {
            inodes[name] = inode
        } else {
            inodes[name] = nextInode
            nextInode += 1
        }
    }

    package func addDirectory(_ path: String) {
        lock.withLock { store(.directory, at: path) }
    }

    package func addFile(_ path: String) {
        lock.withLock { store(.regularFile, at: path) }
    }

    package func addSymbolicLink(_ path: String, to target: String) {
        lock.withLock {
            store(.symbolicLink, at: path)
            links[key(path)] = target
        }
    }

    /// A second name for the object `existing` already names, as `link(2)` makes one.
    package func addHardLink(_ path: String, to existing: String) {
        lock.withLock {
            guard let inode = inodes[key(existing)] else {
                preconditionFailure("hard link target \(existing) is not in the tree")
            }
            store(.regularFile, at: path, inode: inode)
        }
    }

    package func failPath(_ path: String, errno: Int32) {
        lock.withLock { failures[path] = errno }
    }

    /// Every case query fails with this errno.
    package func failCaseQuery(errno: Int32) {
        lock.withLock { caseQueryFailure = errno }
    }

    package func entryKind(at path: String) throws(StateRootFileSystemError) -> StateRootEntryKind {
        let (failure, kind) = lock.withLock { (failures[path], entries[key(path)] ?? .missing) }
        if let failure { throw StateRootFileSystemError(errno: failure) }
        return kind
    }

    package func identity(at path: String) throws(StateRootFileSystemError) -> StateRootFileIdentity? {
        let (failure, inode) = lock.withLock { () -> (Int32?, UInt64?) in
            guard entries[key(path)] != nil else { return (failures[path], nil) }
            return (failures[path], inodes[key(path)])
        }
        if let failure { throw StateRootFileSystemError(errno: failure) }
        return inode.map { StateRootFileIdentity(device: 1, inode: $0) }
    }

    package func canonicalPath(of path: String) throws(StateRootFileSystemError) -> String {
        let (failure, resolved) = lock.withLock { () -> (Int32?, String?) in
            guard entries[key(path)] != nil else { return (failures[path], nil) }
            guard let target = links[key(path)] else { return (failures[path], path) }
            // As realpath(3) does, a link whose target is absent does not resolve.
            return (failures[path], entries[key(target)] == nil ? nil : target)
        }
        if let failure { throw StateRootFileSystemError(errno: failure) }
        guard let resolved else { throw StateRootFileSystemError(errno: ENOENT) }
        return resolved
    }

    package func volumeSupportsCaseSensitiveNames(at directory: String) throws(StateRootFileSystemError) -> Bool? {
        let failure = lock.withLock { caseQueryFailure }
        if let failure { throw StateRootFileSystemError(errno: failure) }
        return caseSensitiveNames
    }

    package func createDirectory(at path: String) throws(StateRootFileSystemError) {
        let failure: Int32? = lock.withLock { () -> Int32? in
            if let failure = failures[path] { return failure }
            if entries[key(path)] != nil { return EEXIST }
            if let failure = missingParentErrno(of: path) { return failure }
            store(.directory, at: path)
            return nil
        }
        if let failure { throw StateRootFileSystemError(errno: failure) }
    }

    /// Caller holds `lock`. The errno mkdir(2) gives when the parent of `path` is absent or is not a
    /// directory. `/` always exists, and a parent link is followed one level, as the OS follows it.
    private func missingParentErrno(of path: String) -> Int32? {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard parent != "/" else { return nil }
        let name = key(parent)
        var kind = entries[name]
        if kind == .symbolicLink, let target = links[name] { kind = entries[key(target)] }
        switch kind {
        case .directory?: return nil
        case nil: return ENOENT
        default: return ENOTDIR
        }
    }
}

/// A scripted writer lease: one holder per canonical root, counted attempts and
/// refusals, and injected failures for the next acquisition or close. Nothing
/// touches the disk. A close that reports failure still releases the root in
/// the fake, as the OS does when close(2) returns an error.
package final class FakeStateWriterLeasing: StateWriterLeasing, @unchecked Sendable {
    private let lock = NSLock()
    private var held: Set<String> = []
    private var nextFailure: StateWriterFailure?
    private var nextClose: StateWriterRelease?
    private var attempts = 0
    private var refusals = 0

    package init() {}

    package var acquireCount: Int { lock.withLock { attempts } }
    package var busyCount: Int { lock.withLock { refusals } }

    package func isHeld(_ root: CanonicalStateRoot) -> Bool {
        lock.withLock { held.contains(root.path) }
    }

    package func failNextAcquisition(_ failure: StateWriterFailure) {
        lock.withLock { nextFailure = failure }
    }

    /// The next close reports `releaseUnknown` with this errno.
    package func failNextRelease(errno: Int32) {
        lock.withLock { nextClose = .releaseUnknown(errno: errno) }
    }

    package func acquire(
        root: CanonicalStateRoot,
        onReleaseFailure: @escaping @Sendable (StateWriterReleaseFailure) -> Void
    ) -> StateWriterAcquisition {
        let refusal: StateWriterAcquisition? = lock.withLock { () -> StateWriterAcquisition? in
            attempts += 1
            if let failure = nextFailure {
                nextFailure = nil
                return .failed(failure)
            }
            if held.contains(root.path) {
                refusals += 1
                return .busy
            }
            held.insert(root.path)
            return nil
        }
        if let refusal { return refusal }
        return .acquired(StateWriterLease(root: root, onReleaseFailure: onReleaseFailure) { [self] in
            finishRelease(root)
        })
    }

    private func finishRelease(_ root: CanonicalStateRoot) -> StateWriterRelease {
        lock.withLock { () -> StateWriterRelease in
            held.remove(root.path)
            let outcome = nextClose ?? .released
            nextClose = nil
            return outcome
        }
    }
}

// MARK: - Runtime file access

/// Stands in for `StateFileAccessing`: one in-memory file per resolved path. It models low-level effects only. A read can
/// report a missing file, a failure, or a file past its budget. A write can fail before it lands or after it lands. Someone
/// else can edit the file before a write or between a write and the next read. It never reports a final outcome: that is
/// the verified replacement's job.
///
/// Scripts are consumed in call order. A read or write with no script behaves as the stored file does. Scripts and the
/// observation log have a fixed capacity, and exceeding it traps, because a test that overruns it has a bug.
package final class FakeStateFileAccess: StateFileAccessing, @unchecked Sendable {
    package static let scriptCapacity = 8
    package static let observationCapacity = 16
    /// How many distinct paths the fake stores. Bytes per file are not capped, so a fixture can hold oversize bytes to exercise a refusal.
    package static let fileCapacity = 8

    /// What one read reports, in place of the stored file.
    package enum ReadScript: Equatable, Sendable {
        /// The stored file, read as a bounded read reports it.
        case actual
        /// A missing file, even when one is stored.
        case missing
        /// This failure.
        case failed(ConfigurationFileError)
    }

    /// How one write lands on the stored file.
    package enum Landing: Equatable, Sendable {
        /// The file is replaced, and the call succeeds.
        case lands
        /// The call fails and the stored file is unchanged.
        case failsBeforeLanding(errno: Int32)
        /// The file is replaced, and then the call fails.
        case landsThenFails(errno: Int32)
    }

    /// A change by another party to the stored file.
    package enum ExternalEdit: Equatable, Sendable {
        case replace(Data)
        case remove
    }

    package struct WriteScript: Equatable, Sendable {
        package let landing: Landing
        /// Applied before the write lands.
        package let editBeforeWrite: ExternalEdit?
        /// Applied after the write, so the next read sees it.
        package let editAfterWrite: ExternalEdit?

        package init(landing: Landing, editBeforeWrite: ExternalEdit? = nil, editAfterWrite: ExternalEdit? = nil) {
            self.landing = landing
            self.editBeforeWrite = editBeforeWrite
            self.editAfterWrite = editAfterWrite
        }
    }

    /// One call the code under test made, in order. A read records its budget and a write its byte count.
    package enum Observation: Equatable, Sendable {
        case read(path: String, limit: Int)
        case write(path: String, count: Int)
    }

    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var readScripts: [ReadScript] = []
    private var writeScripts: [WriteScript] = []
    private var log: [Observation] = []
    private var presenceFailure: ConfigurationPresenceError?
    /// One scheduled edit, applied after the next read of its path returns. It is consumed by that read.
    private var editAfterRead: (path: String, edit: ExternalEdit)?

    package init(files: [String: Data] = [:]) {
        for (path, bytes) in files { store(bytes, at: path) }
    }

    /// The stored bytes at `path`, or nil when no file is stored there.
    package func storedBytes(at path: String) -> Data? {
        lock.withLock { files[path] }
    }

    /// Every call so far, in order.
    package var observations: [Observation] {
        lock.withLock { log }
    }

    /// Replaces the unconsumed read scripts. A scenario with more reads than `scriptCapacity` is a test bug.
    package func scheduleReads(_ scripts: [ReadScript]) {
        precondition(scripts.count <= Self.scriptCapacity, "a fake read script is bounded")
        lock.withLock { readScripts = scripts }
    }

    /// Replaces the unconsumed write scripts. A scenario with more writes than `scriptCapacity` is a test bug.
    package func scheduleWrites(_ scripts: [WriteScript]) {
        precondition(scripts.count <= Self.scriptCapacity, "a fake write script is bounded")
        lock.withLock { writeScripts = scripts }
    }

    /// Caller holds `lock`.
    private func record(_ observation: Observation) {
        precondition(log.count < Self.observationCapacity, "a fake observation log is bounded")
        log.append(observation)
    }

    /// Caller holds `lock`, or is `init`. Every change to the file store goes through here, so the path count has one bound.
    private func store(_ bytes: Data?, at path: String) {
        guard let bytes else {
            files.removeValue(forKey: path)
            return
        }
        if files[path] == nil {
            precondition(files.count < Self.fileCapacity, "a fake file store is bounded")
        }
        files[path] = bytes
    }

    /// Caller holds `lock`.
    private func apply(_ edit: ExternalEdit, at path: String) {
        switch edit {
        case .replace(let bytes): store(bytes, at: path)
        case .remove: store(nil, at: path)
        }
    }

    /// Another party's change to the stored file, applied now. It is not an observation, so it does not consume the log.
    package func externalEdit(_ edit: ExternalEdit, at path: String) {
        lock.withLock { apply(edit, at: path) }
    }

    /// Presence only: it is not an observation, so it does not consume the observation log. A presence failure set by
    /// `schedulePresence` is reported in place of the stored state, until it is cleared.
    package func entryPresence(_ file: StateRootFile) -> Result<Bool, ConfigurationPresenceError> {
        lock.withLock { () -> Result<Bool, ConfigurationPresenceError> in
            if let presenceFailure { return .failure(presenceFailure) }
            return .success(files[file.path] != nil)
        }
    }

    /// Makes every presence check fail with `failure`, or restores the stored state when nil.
    package func schedulePresence(_ failure: ConfigurationPresenceError?) {
        lock.withLock { presenceFailure = failure }
    }

    /// Empties the observation log, so a bounded trace can run past its capacity in segments. The stored files and the scripts stay.
    package func clearObservations() {
        lock.withLock { log.removeAll() }
    }

    /// Makes the next read of `path` apply `edit` once that read has returned, so a test can change a file between a check and a
    /// replacement that follows it. The read itself reports the bytes before the edit. The edit is applied once, and it is not an observation.
    package func scheduleEditAfterNextRead(_ edit: ExternalEdit, at path: String) {
        lock.withLock { editAfterRead = (path: path, edit: edit) }
    }

    /// The same precondition as the OS adapter: a configuration role, and no more than that role's budget. A caller that breaks it is a
    /// bug, so the fake traps where the OS adapter would.
    package func readConfigurationFile(_ file: StateRootFile, limit: Int) -> Result<Data, ConfigurationFileError> {
        precondition(
            ConfigurationFileBudget.limit(for: file.role).map { limit <= $0 } ?? false,
            "a configuration read names a configuration role and no more than its budget"
        )
        return lock.withLock { () -> Result<Data, ConfigurationFileError> in
            record(.read(path: file.path, limit: limit))
            let script = readScripts.isEmpty ? ReadScript.actual : readScripts.removeFirst()
            let result: Result<Data, ConfigurationFileError>
            switch script {
            case .missing:
                result = .failure(.missing)
            case .failed(let error):
                result = .failure(error)
            case .actual:
                if let bytes = files[file.path] {
                    result = bytes.count <= limit ? .success(bytes) : .failure(.unreadable(.tooLarge(limit: limit), closeErrno: nil))
                } else {
                    result = .failure(.missing)
                }
            }
            if let pending = editAfterRead, pending.path == file.path {
                editAfterRead = nil
                apply(pending.edit, at: file.path)
            }
            return result
        }
    }

    package func replaceConfigurationFile(_ file: StateRootFile, bytes: Data) -> Result<Void, ConfigurationFileWriteError> {
        lock.withLock { () -> Result<Void, ConfigurationFileWriteError> in
            record(.write(path: file.path, count: bytes.count))
            let script = writeScripts.isEmpty ? WriteScript(landing: .lands) : writeScripts.removeFirst()
            // An edit before the write lands is an external change after the caller's pre-read check (decision 0027).
            if let edit = script.editBeforeWrite { apply(edit, at: file.path) }
            let result: Result<Void, ConfigurationFileWriteError>
            switch script.landing {
            case .lands:
                store(bytes, at: file.path)
                result = .success(())
            case .failsBeforeLanding(let errno):
                result = .failure(.writeFailed(errno: errno))
            case .landsThenFails(let errno):
                store(bytes, at: file.path)
                result = .failure(.writeFailed(errno: errno))
            }
            if let edit = script.editAfterWrite { apply(edit, at: file.path) }
            return result
        }
    }
}

/// A configuration profile's forced values, set by a test or simulator. `@unchecked Sendable`: `values` holds
/// property-list values and is read and written only under `lock`.
package final class FakeManagedPreferences: ManagedPreferencesReading, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any]

    package init(_ values: [String: Any] = [:]) {
        self.values = values
    }

    package func set(_ values: [String: Any]) {
        lock.withLock { self.values = values }
    }

    package func managedValue(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }
}

/// Scripted HTTPS probe outcomes, by host, for a test or simulator. A host with no script is unreachable. Every request
/// is recorded. All mutable state is protected by the lock.
package final class FakeTrustedNetworkProbe: TrustedNetworkProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [String: TrustedNetworkProbeOutcome]
    private var delays: [String: Duration] = [:]
    private var requests: [TrustedNetworkProbeRequest] = []
    private var nextGate: Task<Void, Never>?

    package init(_ outcomes: [String: TrustedNetworkProbeOutcome] = [:]) {
        self.outcomes = outcomes
    }

    package func set(_ outcome: TrustedNetworkProbeOutcome, for host: String, after delay: Duration = .zero) {
        lock.withLock {
            outcomes[host] = outcome
            delays[host] = delay
        }
    }

    package var recorded: [TrustedNetworkProbeRequest] {
        lock.withLock { requests }
    }

    /// Park the next request until the returned release is called, even if its owner cancels the attempt.
    package func holdNext() -> @Sendable () -> Void {
        let (stream, release) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            nextGate = Task { for await _ in stream {} }
        }
        return { release.finish() }
    }

    package func probe(_ request: TrustedNetworkProbeRequest) async -> TrustedNetworkProbeOutcome {
        let (outcome, delay, gate) = lock.withLock {
            requests.append(request)
            defer { nextGate = nil }
            return (outcomes[request.probe.host] ?? .unreachable, delays[request.probe.host] ?? .zero, nextGate)
        }
        await gate?.value
        if delay > .zero {
            do { try await Task.sleep(for: delay) } catch { return .timeout }
        }
        return outcome
    }
}

/// Cisco Secure Client's profile directory in memory, for a test or simulator. `@unchecked Sendable`: `files` is read
/// and written only under `lock`.
package final class FakeCiscoProfileDirectory: CiscoProfileDirectoryReading, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [(file: CiscoProfileFile, data: Data)] = []
    private var reads = 0

    package init() {}

    /// As in the real directories, the same filename can occur at two paths.
    package func set(_ path: String, contents: String, modified: Date = Date()) {
        let data = Data(contents.utf8)
        let file = CiscoProfileFile(path: path, modified: modified, size: data.count)
        lock.withLock {
            files.removeAll { $0.file.path == path }
            files.append((file, data))
            files.sort { $0.file.path < $1.file.path }
        }
    }

    package func remove(_ path: String) {
        lock.withLock { files.removeAll { $0.file.path == path } }
    }

    /// How many times a file's contents were read.
    package var contentReads: Int {
        lock.withLock { reads }
    }

    package func profileFiles() -> [CiscoProfileFile] {
        lock.withLock { files.map(\.file) }
    }

    package func contents(of file: CiscoProfileFile, limit: Int) -> Data? {
        lock.withLock {
            reads += 1
            guard let data = files.first(where: { $0.file.path == file.path })?.data, data.count <= limit else { return nil }
            return data
        }
    }
}

/// User notifications in memory, for a test or the harness. It records what was posted and delivers a response a test sends.
@MainActor
package final class FakeUserNotifications: UserNotifying {
    package struct Posted: Equatable {
        package let title: String
        package let body: String
        /// Set for a trust suggestion.
        package let suggestionID: String?
    }

    package private(set) var posted: [Posted] = []
    package private(set) var authorizationRequests = 0
    private var handler: (@MainActor (TrustNotificationResponse) -> Void)?

    package init() {}

    package var trustSuggestions: [Posted] { posted.filter { $0.suggestionID != nil } }

    package func requestAuthorization() { authorizationRequests += 1 }

    package func post(title: String, body: String) {
        posted.append(Posted(title: title, body: body, suggestionID: nil))
    }

    package func postTrustSuggestion(title: String, body: String, suggestionID: String) {
        posted.append(Posted(title: title, body: body, suggestionID: suggestionID))
    }

    package func onTrustResponse(_ handler: @escaping @MainActor (TrustNotificationResponse) -> Void) {
        self.handler = handler
    }

    /// What the system delivers when the user acts on a trust suggestion.
    package func respond(_ action: TrustNotificationAction, to suggestionID: String?) {
        handler?(TrustNotificationResponse(action: action, suggestionID: suggestionID))
    }
}

/// The setup's record in memory. `loadProblem` makes the record unreadable; `saveError` makes saving fail.
package final class FakeSetupStateStore: SetupStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: SetupState
    private var _loadProblem: String?
    private var _saveError: (any Error)?

    package init(state: SetupState = SetupState()) {
        _state = state
    }

    package var state: SetupState {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }

    package var loadProblem: String? {
        get { lock.withLock { _loadProblem } }
        set { lock.withLock { _loadProblem = newValue } }
    }

    package var saveError: (any Error)? {
        get { lock.withLock { _saveError } }
        set { lock.withLock { _saveError = newValue } }
    }

    package func load() -> (state: SetupState, problem: String?) {
        lock.withLock { _loadProblem.map { (SetupState(), $0) } ?? (_state, nil) }
    }

    package func save(_ state: SetupState) throws {
        try lock.withLock {
            if let error = _saveError { throw error }
            _state = state
        }
    }
}
