// SPDX-License-Identifier: Apache-2.0
import Foundation

public enum HelperProtocolVersion {
    public static let current = 5

    /// Oldest request version the helper still honours.
    ///
    /// The helper outlives the app that installed it. Rolling the app back —
    /// or running an older build alongside — leaves a newer helper answering
    /// older clients, and those clients are already in the field with an
    /// exact-match guard on the response version: they reject anything that is
    /// not their own number and, because the mismatch surfaces as
    /// `communicationFailed`, they rethrow instead of degrading to AppleScript.
    /// A helper that spoke only its own version therefore bricked *every*
    /// privileged operation for a rolled-back app until the helper was
    /// uninstalled by hand.
    ///
    /// 3 is the floor, and it is a trade-off rather than a claim that nothing
    /// changed. v4 mostly *adds* commands, but it also tightened one that
    /// already existed: `setProxyBypass` took a bare service name in v3 and
    /// forwarded the domains to `networksetup` unvalidated, where v4 requires
    /// at least one domain or the `Empty` sentinel and validates every entry.
    /// A rolled-back v3 client whose bypass list is empty sends a one-value
    /// frame, and this helper refuses it.
    ///
    /// That is accepted because both alternatives are worse. Raising the floor
    /// to 4 does not rescue the rolled-back client, it bricks it: a refused
    /// request is answered stamped `current`, which is exactly the
    /// exact-match mismatch that made *every* privileged operation fail before
    /// this range existed. And honouring a one-value v3 frame as "clear the
    /// list" would have the helper act on a zero-domain request — the one
    /// thing the tightening exists to prevent, since a caller that lost its
    /// argument list is otherwise indistinguishable from one that means
    /// "clear". v3 cleared nothing here either: `networksetup
    /// -setproxybypassdomains <service>` with no domains answers with its
    /// usage text and changes nothing, and the v3 helper only looked like it
    /// worked because it discarded the exit status.
    ///
    /// The rule this version got wrong, for the next one: the floor says which
    /// *frames* the helper will read, not that every readable frame is still
    /// accepted — each command's own validation is the authority on shape.
    /// Tightening an existing command is a compatibility break, and it has to
    /// be recorded here with its consequence for old clients, never inferred
    /// from the floor.
    ///
    /// Under that rule, recorded rather than inferred: within v4,
    /// `validateDomain` moved in **both** directions (see `DomainNameSyntax`
    /// for why LDH was the wrong grammar for a resolver domain).
    ///
    /// *Loosened* to accept `_` in a label. Not a compatibility break, but it
    /// does widen what root will act on, which is the part worth stating
    /// plainly: `_` is inert both as a path component under `/etc/resolver/`
    /// and as argv to `networksetup`, and the shapes that are not inert (`/`,
    /// NUL, a leading `-`, an empty or absent label) are all still refused.
    ///
    /// *Tightened* to bound each label at 63 octets (RFC 1035 §2.3.4). The old
    /// regex bounded only the whole name at 253 and left the label unbounded,
    /// so it accepted a single 100-character label; this one refuses it. That
    /// is a tightening, so by the rule above it is recorded here rather than
    /// left to be inferred — do not read the loosening as the whole story. It
    /// does not move the floor: 63 octets is the protocol's own hard limit, so
    /// an over-long label could never have resolved, and no client that was
    /// getting a working resolver file loses one. A client that was sending
    /// such a name now gets a clean refusal that names the label, instead of a
    /// file that silently could never answer.
    ///
    /// The asymmetry to expect while it rolls out: this ships in the helper
    /// binary, so it takes effect only after `sudo ./install-helper.sh`. Until
    /// then a new app sending `foo_bar.example` to an old helper gets a clean
    /// refusal from the old validator — the request fails, nothing is written,
    /// and the failure names the domain. That is the correct outcome for a
    /// helper that cannot yet honour it.
    ///
    /// Also within v4, recorded rather than inferred, two more moves:
    ///
    /// *Tightened* `validateIPAddress` from `^[0-9a-fA-F:]+$` to `inet_pton`.
    /// The old check accepted `::::::`, `ffff`, `:` and `999.53.53.53` as DNS
    /// servers; the new one refuses anything the resolver itself would not
    /// parse. No working client loses anything: a value the old check passed
    /// and the new one refuses was never an address, and `networksetup` was
    /// rejecting or misreading it anyway. A client that was sending one gets
    /// a clean refusal naming the value.
    ///
    /// *Added* `HelperResponse.refusal`, an optional field the helper sets when
    /// it declines to talk to a peer — where it used to close the socket with
    /// nothing written. Additive on the wire: a v3/v4 client that predates the
    /// field decodes the frame as an ordinary failed command, which is
    /// already better than the EOF it got before, since that EOF was read as
    /// "helper unreachable" and raised an admin prompt. The frame is stamped
    /// `current` because it is written before the request is read, so a
    /// client with an exact-match guard on an older version still falls
    /// back — the behaviour it had before, not a regression.
    /// v5 adds compare-network-settings; v3/v4 command semantics are unchanged.
    /// v5 clients require v5 for scoped writes and never degrade them to networksetup.
    ///
    /// *Added* within v5, recorded rather than inferred: `dns-relay-status`,
    /// `HelperResponse.dnsRelay` and `HelperResponse.features` (#201). Not a
    /// bump, on purpose. A v6 would make every installed v5 helper refuse
    /// every frame as unsupported, and the client's exact-match guard would
    /// then send every privileged operation to an admin prompt, or fail a
    /// scoped write outright, until the user reinstalls. Added this way, a v5 helper that predates the command
    /// cannot decode it and answers "Invalid request" stamped 5, which the
    /// client reads as "no witness" and nothing else; both fields are
    /// optional, so a client that predates them ignores the keys.
    ///
    /// *Added* within v5 in the same way: `vpn-dns-override-arm`, `-disarm`
    /// and `-status`, `HelperResponse.vpnDNSOverride` and the feature
    /// `vpn-dns-override-key` (decision 0049). A helper without the feature is
    /// never sent them.
    ///
    /// *Added* within v5 in the same way: up to four DNS server addresses
    /// after the port of `start-dns-relay`, and the feature
    /// `dns-relay-fallback` (decision 0077). A helper without the feature
    /// reads the port and ignores the rest, so they are sent to any helper.
    public static let minimumSupported = 3

    public static func isSupported(_ version: Int) -> Bool {
        (minimumSupported...current).contains(version)
    }

    /// The version to stamp on a reply.
    ///
    /// Deliberately the *requester's* version, not ours: the whole point is to
    /// satisfy an older client's exact-match guard. Returns `nil` for a version
    /// outside the supported range, where the caller must answer with `current`
    /// instead — a client we are refusing should be told what we actually
    /// speak, so a genuine mismatch stays diagnosable rather than being
    /// papered over by echoing whatever it asked for.
    public static func replyVersion(forRequest version: Int) -> Int? {
        isSupported(version) ? version : nil
    }
}

public enum HelperCommand: String, Codable, Sendable, CaseIterable {
    case applyDNS = "apply-dns"
    case removeDNS = "remove-dns"
    case applySystemProxy = "apply-system-proxy"
    case clearSystemProxy = "clear-system-proxy"
    case setProxyBypass = "set-proxy-bypass"
    case setAutoproxyURL = "set-autoproxy-url"
    case disableAutoproxy = "disable-autoproxy"
    /// Writes one manual-proxy endpoint and its on/off state, in that order.
    /// Values: `service, kind ("web" | "secure"), host, port, state ("on" | "off")`.
    ///
    /// The host argument carries three instructions, on the pattern
    /// `setProxyBypass` and `setDNSServers` already use: empty (with an empty
    /// port) writes only the state, the `Empty` sentinel clears the address,
    /// and a host/port pair writes that address.
    ///
    /// All three are needed, and none is expressible through
    /// `applySystemProxy`. `networksetup` keeps host and port on a *disabled*
    /// proxy, so putting a user's endpoint back without switching it on is a
    /// real requirement; so is putting back an asymmetric pair (web and secure
    /// at different addresses, or only one of them enabled); and so is blanking
    /// the address on a service that had none before us, which otherwise keeps
    /// Conduit's own address in a field the user can re-enable by hand.
    case setWebProxyEndpoint = "set-web-proxy-endpoint"
    /// Writes the autoproxy URL and its on/off state, in that order.
    /// Values: `service, url, state ("on" | "off")`. An empty URL writes only
    /// the state.
    ///
    /// The ordering is load-bearing, which is why it lives inside one command
    /// rather than being left to the caller: `-setautoproxyurl` **enables**
    /// autoproxy as a side effect (verified on macOS 26; documented in neither
    /// `man networksetup` nor the usage string), so the state must be written
    /// last or restoring a configured-but-disabled URL silently switches the
    /// user's automatic proxy configuration on.
    case setAutoproxy = "set-autoproxy"
    case setDNSServers = "set-dns-servers"
    /// Values: `port, server...`, as `HelperDNSRelayStart` reads them.
    case startDNSRelay = "start-dns-relay"
    case stopDNSRelay = "stop-dns-relay"
    case startTCPRelay = "start-tcp-relay"
    case stopTCPRelay = "stop-tcp-relay"
    /// One bounded JSON NetworkSettingsRequest; ID-addressed compare-and-write under SCPreferences lock.
    case compareNetworkSettings = "compare-network-settings"
    /// Reports what the DNS relay is doing and what a fresh query to its
    /// target found, in `HelperResponse.dnsRelay`. No values; changes nothing.
    case dnsRelayStatus = "dns-relay-status"
    /// Values: `service, server...`. Records intent; the helper publishes its own key while it holds (decision 0049).
    case vpnDNSOverrideArm = "vpn-dns-override-arm"
    case vpnDNSOverrideDisarm = "vpn-dns-override-disarm"
    case vpnDNSOverrideStatus = "vpn-dns-override-status"
    case ping = "ping"
}

/// What a helper can do beyond its protocol version's baseline, listed on
/// its ping reply. An app tells a helper that predates a feature from one
/// that is busy by its absence here, without sending a command that fails.
public enum HelperFeature: String, Codable, Sendable, CaseIterable {
    case dnsRelayStatus = "dns-relay-status"
    /// Not `vpn-dns-override`: a helper that advertised that name rewrote the VPN's key and knows none of these commands.
    case vpnDNSOverride = "vpn-dns-override-key"
    /// The relay on port 53 answers from the network's own DNS servers once the process that started it is gone (decision 0077).
    case dnsRelayFallback = "dns-relay-fallback"
}

/// What `start-dns-relay` asks for: the forwarder's port, and the DNS servers set by hand on this Mac before Conduit. The
/// helper asks those once Conduit is gone, when the network itself names none (decision 0077).
public struct HelperDNSRelayStart: Equatable, Sendable {
    public static let maximumManualServers = 4

    public let port: Int
    public let manualServers: [String]

    /// Keeps the first usable servers, up to the limit.
    public init(port: Int, manualServers: [String] = []) {
        self.port = port
        self.manualServers = Array(VPNDNSOverrideValidation.failoverServers(manualServers).prefix(Self.maximumManualServers))
    }

    /// Nil when any value is out of shape: a port that is not one, a server that is not an address or is this Mac, or too many.
    public init?(values: [String]) {
        let servers = Array(values.dropFirst())
        guard let port = values.first.flatMap(Int.init), HelperInputValidator.validatePort(port),
              servers.count <= Self.maximumManualServers,
              servers.allSatisfy(VPNDNSOverrideValidation.isTunnelServer) else { return nil }
        self.init(port: port, manualServers: servers)
    }

    public var values: [String] { [String(port)] + manualServers }
}

/// The reply to `vpn-dns-override-status` while an arm is held.
public struct HelperVPNDNSOverrideStatus: Codable, Sendable, Equatable {
    public var serviceID: String
    public var servers: [String]
    public var published: Bool
    /// Why the key is not published, while it is not.
    public var reason: String?
    /// Whether the caller asking is the one that armed it.
    public var owned: Bool
    /// The relay's port the key names, while it is published.
    public var port: Int?

    public init(serviceID: String, servers: [String], published: Bool, reason: String? = nil, owned: Bool, port: Int? = nil) {
        self.serviceID = serviceID
        self.servers = servers
        self.published = published
        self.reason = reason
        self.owned = owned
        self.port = port
    }
}

/// The reply to `dns-relay-status`.
public struct HelperDNSRelayStatus: Codable, Sendable, Equatable {
    public enum Target: String, Codable, Sendable {
        /// The kernel refused the target port: nothing serves it.
        case refused
        case answered
        /// No reply within the helper's bound.
        case silent
        case notRunning
    }

    /// Whether this helper's relay holds `127.0.0.1:53`.
    public var listening: Bool
    public var targetPort: Int?
    public var target: Target
    /// Optional on the wire: an older helper never sends it and an older client ignores it.
    public var tcpListening: Bool?

    public init(listening: Bool, targetPort: Int?, target: Target, tcpListening: Bool? = nil) {
        self.listening = listening
        self.targetPort = targetPort
        self.target = target
        self.tcpListening = tcpListening
    }
}

public enum HelperInputValidator {
    private static let serviceNameRegex = try! NSRegularExpression(
        pattern: #"^[a-zA-Z0-9 \-_\(\)\./]+$"#
    )
    /// Bypass entries are not domains. Real lists carry `*.local`,
    /// `169.254/16`, `.example.com` and bare addresses, none of which pass
    /// `validateDomain` — which is why this argument went unvalidated until
    /// now, the only helper input that did. The set below is what
    /// `networksetup` actually accepts, minus everything that could be read as
    /// something other than a host pattern.
    ///
    /// A leading `-` is rejected separately: these reach `networksetup` as
    /// argv, so an entry that looks like a flag is the one shape that changes
    /// what the command does.
    ///
    /// Brackets are in the set because bracketed IPv6 literals are: `[::1]` is
    /// in this product's own shipped `routing.noProxyHosts` default, and a
    /// validator that rejects the value the app applies out of the box fails
    /// every admin-required apply on a stock install. They are also what a
    /// captured prior list carries back into a restore, since the bypass list
    /// is read off the machine verbatim. Neither `[` nor `]` is a shell
    /// metacharacter that survives `shellQuoted`, and as argv they are inert.
    private static let proxyBypassEntryRegex = try! NSRegularExpression(
        pattern: #"^[a-zA-Z0-9*._:/\[\]\-]+$"#
    )

    /// Delegates to `DomainNameSyntax`, which is the package's one domain
    /// grammar. This used to carry its own regex, byte-identical to the one in
    /// `DNSManager` — two copies of a rule that has to be the same rule,
    /// because a name the app accepts and the helper refuses is a privileged
    /// operation that fails for no reason the user can see.
    public static func validateDomain(_ domain: String) -> Bool {
        DomainNameSyntax.isValid(domain)
    }

    /// Delegates to `IPAddressSyntax`, the package's one address grammar,
    /// for the same reason `validateDomain` delegates to `DomainNameSyntax`.
    /// The regex this replaced, `^[0-9a-fA-F:]+$`, answered "is this spelled
    /// out of IPv6 characters" — it accepted `::::::`, `ffff` and `:` — which
    /// is not a question any caller here was asking of a value that becomes
    /// argv to a root-privileged `networksetup -setdnsservers`. Recorded as a
    /// tightening on `HelperProtocolVersion.minimumSupported`.
    public static func validateIPAddress(_ address: String) -> Bool {
        IPAddressSyntax.isLiteral(address)
    }

    public static func validateServiceName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128 else { return false }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return serviceNameRegex.firstMatch(in: name, range: range) != nil
    }

    public static func validatePort(_ port: String) -> Bool {
        guard let p = Int(port), p >= 1, p <= 65535 else { return false }
        return true
    }

    public static func validateAutoproxyURL(_ url: String) -> Bool {
        guard url.count <= 2_048, !containsControlCharacters(url) else { return false }
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              parsed.host != nil,
              parsed.user == nil,
              parsed.password == nil else { return false }
        return scheme == "http" || scheme == "https"
    }

    public static func validatePort(_ port: Int) -> Bool {
        port >= 1 && port <= 65535
    }

    /// The sentinel that clears a list-valued setting. `networksetup` spells it
    /// `Empty` for bypass domains and `empty` for DNS servers; both are matched
    /// case-insensitively so callers need not care which surface they are on.
    public static let emptyListSentinel = "Empty"

    public static func isEmptyListSentinel(_ value: String) -> Bool {
        value.lowercased() == "empty"
    }

    public static func validateProxyBypassEntry(_ entry: String) -> Bool {
        guard !entry.isEmpty, entry.count <= 253, !entry.hasPrefix("-") else { return false }
        let range = NSRange(entry.startIndex..<entry.endIndex, in: entry)
        return proxyBypassEntryRegex.firstMatch(in: entry, range: range) != nil
    }

    /// Which of the two manual-proxy endpoints a `setWebProxyEndpoint` targets.
    public static func validateWebProxyKind(_ kind: String) -> Bool {
        kind == "web" || kind == "secure"
    }

    public static func validateProxyState(_ state: String) -> Bool {
        state == "on" || state == "off"
    }

    /// An endpoint argument pair, which encodes three instructions:
    ///
    /// - both empty — leave the address alone, write only the state
    /// - host == `Empty`, port empty — clear the address
    /// - host and port both set — write that address
    ///
    /// Host and port otherwise travel together: `networksetup -setwebproxy`
    /// takes both or neither, and a half-specified pair would either be
    /// rejected by the tool or — worse, with a port of `0`, which is what
    /// `-getwebproxy` reports for a service that never had one — written as a
    /// live but unusable endpoint.
    public static func validateOptionalEndpoint(host: String, port: String) -> Bool {
        if host.isEmpty && port.isEmpty { return true }
        if isEmptyListSentinel(host) { return port.isEmpty }
        guard !host.isEmpty, !port.isEmpty else { return false }
        guard validateIPAddress(host) || validateDomain(host) else { return false }
        return validatePort(port)
    }

    public static func validateRelayBindHost(_ host: String) -> Bool {
        host == "127.0.0.1" || host == "127.44.3.0"
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7f
        }
    }
}

public struct HelperRequest: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var command: HelperCommand
    public var values: [String]

    public init(
        protocolVersion: Int = HelperProtocolVersion.current,
        command: HelperCommand,
        values: [String]
    ) {
        self.protocolVersion = protocolVersion
        self.command = command
        self.values = values
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion
        case command
        case values
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? 0
        command = try container.decode(HelperCommand.self, forKey: .command)
        values = try container.decodeIfPresent([String].self, forKey: .values) ?? []
    }
}

/// Why the helper would not *talk* to a peer, as distinct from having run a
/// command that failed.
///
/// The helper used to answer an unauthorized peer by closing the socket
/// with nothing written. The client read EOF, reported
/// `communicationFailed("Empty response")`, classified that as "helper
/// unreachable", and degraded to the AppleScript fallback — an admin
/// password prompt, raised by a *denial*. For relay commands the fallback
/// then threw "Relay commands require the privileged helper", so the user
/// typed a password and the relay still did not start.
///
/// Two reasons, because they want opposite handling. `unauthorized` is a
/// verdict: the peer's uid is not the console user's, or its code signature
/// fails the caller pin (#46), and asking again changes nothing.
///
/// The pin reuses `unauthorized` rather than adding a case, on purpose. A
/// new case decodes as `nil` in every client already installed (see
/// `HelperResponse.init(from:)`), which turns the refusal back into an
/// ordinary failed command: the status probe would read "not responding"
/// and offer to repair the helper, an admin prompt that fixes nothing. `unauthorized` is already handled everywhere as "stop,
/// no prompt, show it", and the `errorMessage` says which rule refused. `noConsoleUser` is a moment: `SCDynamicStoreCopyConsoleUser`
/// reports uid 0 at the loginwindow and during a fast-user switch, and an app
/// launched at login can reach the helper before the console user is
/// published. That one is state to show and reconcile past, not to wait on.
public enum HelperRefusal: String, Codable, Sendable, Equatable {
    case unauthorized
    case noConsoleUser
}

public struct HelperResponse: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var success: Bool
    public var errorMessage: String?
    public var exitCode: Int32?
    public var standardOutput: String?
    public var standardError: String?
    /// Set only on a refusal to talk; `nil` on every other frame, including
    /// an ordinary failed command. Optional, so a helper that predates it
    /// simply never sends it and a client that predates it ignores the key.
    public var refusal: HelperRefusal?
    /// Set only on a `dns-relay-status` reply.
    public var dnsRelay: HelperDNSRelayStatus?
    /// Set only on a ping reply, by a helper that has any. Unknown names are
    /// dropped on decode.
    public var features: [HelperFeature]?
    public var vpnDNSOverride: HelperVPNDNSOverrideStatus?

    public static func ok() -> HelperResponse {
        HelperResponse(protocolVersion: HelperProtocolVersion.current, success: true)
    }

    public static func error(_ message: String) -> HelperResponse {
        HelperResponse(protocolVersion: HelperProtocolVersion.current, success: false, errorMessage: message)
    }

    public static func refused(_ refusal: HelperRefusal, _ message: String) -> HelperResponse {
        HelperResponse(
            success: false,
            errorMessage: message,
            refusal: refusal
        )
    }

    public init(
        protocolVersion: Int = HelperProtocolVersion.current,
        success: Bool,
        errorMessage: String? = nil,
        exitCode: Int32? = nil,
        standardOutput: String? = nil,
        standardError: String? = nil,
        refusal: HelperRefusal? = nil,
        dnsRelay: HelperDNSRelayStatus? = nil,
        features: [HelperFeature]? = nil,
        vpnDNSOverride: HelperVPNDNSOverrideStatus? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.success = success
        self.errorMessage = errorMessage
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.refusal = refusal
        self.dnsRelay = dnsRelay
        self.features = features
        self.vpnDNSOverride = vpnDNSOverride
    }

    enum CodingKeys: String, CodingKey {
        case protocolVersion
        case success
        case errorMessage
        case exitCode
        case standardOutput
        case standardError
        case refusal
        case dnsRelay
        case features
        case vpnDNSOverride
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try container.decodeIfPresent(Int.self, forKey: .protocolVersion) ?? HelperProtocolVersion.current
        success = try container.decode(Bool.self, forKey: .success)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        exitCode = try container.decodeIfPresent(Int32.self, forKey: .exitCode)
        standardOutput = try container.decodeIfPresent(String.self, forKey: .standardOutput)
        standardError = try container.decodeIfPresent(String.self, forKey: .standardError)
        // Unknown values decode as `nil` rather than failing the frame: a
        // refusal reason this client does not know is still a refusal.
        refusal = try? container.decodeIfPresent(HelperRefusal.self, forKey: .refusal)
        dnsRelay = try? container.decodeIfPresent(HelperDNSRelayStatus.self, forKey: .dnsRelay)
        features = try container.decodeIfPresent([String].self, forKey: .features)?.compactMap(HelperFeature.init(rawValue:))
        vpnDNSOverride = try? container.decodeIfPresent(HelperVPNDNSOverrideStatus.self, forKey: .vpnDNSOverride)
    }
}

public enum HelperConstants {
    public static let socketPath = "/var/run/io.github.srps.Conduit.Helper.sock"
    public static let binaryInstallPath = "/Library/PrivilegedHelperTools/io.github.srps.Conduit.Helper"
    public static let launchdPlistPath = "/Library/LaunchDaemons/io.github.srps.Conduit.Helper.plist"
    public static let serviceLabel = "io.github.srps.Conduit.Helper"
    /// Unified-log subsystem shared by the helper and the app, so one
    /// `log show --predicate 'subsystem == "…"'` reads both in order.
    public static let logSubsystem = "io.github.srps.Conduit"
    /// One release wrote the helper log to a file via launchd's
    /// `StandardErrorPath`, rotated by a `newsyslog(8)` drop-in. Both
    /// installers remove these leftovers so an upgrade does not leave a
    /// root-owned rotation rule for a file nothing writes.
    public static let legacyLogPath = "/var/log/io.github.srps.Conduit.Helper.log"
    public static let legacyNewsyslogConfPath = "/etc/newsyslog.d/io.github.srps.Conduit.Helper.conf"
    /// The code-signing requirement a caller must satisfy (#46), written by
    /// `install-helper.sh` from the app bundle it installs against. Absent
    /// means identity is not enforced. See `HelperCallerPolicyFile`.
    package static let callerRequirementDirectory = "/Library/Application Support/io.github.srps.Conduit"
    package static let callerRequirementPath = callerRequirementDirectory + "/helper-callers.req"
    /// What the DNS relay needs to answer again after the helper or the Mac restarts (decision 0077). There while the relay is wanted.
    package static let dnsRelayRecordPath = callerRequirementDirectory + "/dns-relay.json"
    /// Where a helper that rewrote the VPN's key kept its originals; read once at start, then deleted.
    package static let legacyVPNDNSOverrideRecordPath = "/var/run/io.github.srps.Conduit.Helper/vpn-dns-override.json"
    /// Not a UUID, so no VPN client's service shares it.
    package static let vpnDNSOverrideServiceID = "io.github.srps.Conduit.dns-relay"
    /// The fail-safe relay the helper's own key names; the relay on `:53` serves the physical services.
    package static let vpnDNSOverrideRelayPort = 15353
}
