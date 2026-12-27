// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import PlatformMac
import ProxyKernel
import SwiftUI

/// Split DNS, the forwarder, DoH providers, and DNS intercept, with the
/// forwarder's live counters and Test DNS above them.
struct DNSSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var runtime: RuntimePresentationAdapter

    private var problems: ConfigFieldProblems { ConfigFieldProblems(config: appState.config) }

    var body: some View {
        ConfigureSection {
            VStack(alignment: .leading, spacing: 8) {
                LiveStatusStrip(
                    runState: runtime.dnsRunState,
                    title: "DNS forwarder",
                    chips: liveChips
                ) {
                    Button("Test DNS") { appState.testDNS() }
                        .controlSize(.small)
                        .disabled(!appState.canTestDNS)
                }
                // Under the strip, not in it: the strip's chips have no room to give up.
                if appState.dnsTest != .idle {
                    DNSTestStatus(test: appState.dnsTest)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.horizontal, 14)
                }
                if HelperStatusPresentation.suggestsInstall(for: appState.helperStatus) {
                    HelperHintBanner()
                }
            }
        } content: {
            let problems = problems

            Section {
                Toggle(isOn: $appState.platformConfig.manageDNSResolvers) {
                    HStack(spacing: 4) {
                        Text("Manage /etc/resolver split DNS")
                        Text(HelperStatusPresentation.privilegeHint(for: appState.helperStatus))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(appState.config.dnsEntries) { entryValue in
                    if let entry = dnsEntryBinding(id: entryValue.id) {
                        dnsEntryEditor(entry, id: entryValue.id)
                    }
                }

                HStack(spacing: 8) {
                    Button("Add DNS Entry") {
                        appState.config.dnsEntries.append(DomainDNSEntry(domain: "", servers: []))
                    }
                    Button("Auto-detect from VPN") {
                        let detected = VPNDNSDetector.detect()
                        let existingDomains = Set(appState.config.dnsEntries.map(\.domain))
                        for config in detected {
                            for entry in config.toDNSEntries() where !existingDomains.contains(entry.domain) {
                                appState.config.dnsEntries.append(entry)
                            }
                        }
                    }
                    .help("Detect corporate DNS servers pushed by your VPN connection and add them as split-DNS entries.")
                    Spacer()
                }
            } header: {
                Text("Split DNS")
            }

            trustedNetworksSection

            Section {
                Toggle(isOn: $appState.platformConfig.manageSystemDNS) {
                    HStack(spacing: 4) {
                        Text("Manage system DNS")
                        Text(HelperStatusPresentation.privilegeHint(for: appState.helperStatus))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                ConfigFieldRow("Listen Port", problem: problems.message(for: "dns.forwarderPort")) {
                    TextField("Listen Port", value: $appState.config.dnsForwarderPort, format: .number.grouping(.never))
                        .accessibilityLabel("DNS forwarder port")
                }
                if appState.platformConfig.manageSystemDNS {
                    SettingsNote("Port 53 relay runs in the privileged helper. The forwarder listens on the port above.")
                }
            } header: {
                Text("DNS Forwarder")
            } footer: {
                SettingsNote("The forwarder resolves external domains via DNS-over-HTTPS when internal DNS returns NXDOMAIN. Managing system DNS points macOS at the local forwarder (port 53) so all apps use DoH for external domains; the original settings are restored on stop or crash recovery.")
            }

            Section {
                LabeledContent("Providers") {
                    HostListEditor(
                        entries: $appState.config.dohProviders,
                        placeholder: "https://dns.example.com/dns-query",
                        accessibilityName: "DoH provider"
                    )
                    .help("Tried top to bottom; the first reachable provider answers the query.")
                }
                CopyableValueRow(label: "Test with", value: "dig @127.0.0.1 -p \(appState.config.dnsForwarderPort) www.google.com")
                CopyableValueRow(label: "Standalone CLI", value: "pm-dns --port \(appState.config.dnsForwarderPort) --verbose")
            } header: {
                Text("DoH Providers")
            } footer: {
                SettingsNote("DNS-over-HTTPS providers tried in order for external domains. Each must support the JSON API (?name=&type= with Accept: application/dns-json).")
            }

            Section {
                Toggle("Enable transparent proxy", isOn: $appState.config.transparentProxyEnabled)

                if appState.config.transparentProxyEnabled {
                    let ipProblem = Self.transparentProxyIPProblem(appState.config)
                    ConfigFieldRow("Intercept IP", problem: ipProblem, width: 260) {
                        TextField("Intercept IP", text: $appState.config.transparentProxyIP)
                            .accessibilityLabel("Transparent proxy intercept IP")
                    }
                    SettingsNote("Dedicated loopback IP for intercepted traffic. Default 127.44.3.0 avoids conflicts with dev servers on 127.0.0.1.")
                    ConfigFieldRow("Listen Port", problem: problems.message(for: "dns.transparentProxyPort")) {
                        TextField("Listen Port", value: $appState.config.transparentProxyPort, format: .number.grouping(.never))
                            .accessibilityLabel("Transparent proxy listen port")
                    }
                }

                // The rule list is shown whenever there are rules, not only while
                // the feature is on. `ProxyConfig.validate()` checks every rule
                // regardless of the toggle — it has to, the teardown path derives
                // its file set from all of them — so a rule that is refused while
                // the feature is off still puts "Configuration problem" in the
                // banner. Hiding the list then left that banner pointing at a
                // field the user could not see, let alone fix.
                if Self.interceptRulesAreShown(in: appState.config) {
                    interceptRules
                }
            } header: {
                Text("DNS Intercept + Transparent Proxy")
            } footer: {
                if Self.interceptRulesAreShown(in: appState.config) {
                    if appState.config.transparentProxyEnabled {
                        SettingsNote("Intercepts DNS queries for matched domains and routes their traffic through the corporate proxy transparently, for apps that bypass HTTP_PROXY (e.g. Cursor's http2.connect). Requires the DNS forwarder and system DNS management; the helper is required for the port 443 relay.")
                    } else {
                        SettingsNote("Transparent proxy is off. These rules are kept so their resolver files can be cleaned up, and are still checked on save.")
                    }
                } else {
                    SettingsNote("Intercept DNS queries for matched domains and route their traffic through the corporate proxy transparently. Solves apps like Cursor that bypass HTTP_PROXY (http2.connect).")
                }
            }

            ConflictList(conflicts: problems.conflicts(mentioning: ["dns.", "DNS forwarder port", "transparent proxy port"]))
        }
    }

    // MARK: - Live chips

    private var liveChips: [(label: String, value: String)] {
        guard runtime.dnsRunState == .running || runtime.dnsQueryCount > 0 else {
            return [("", runtime.dnsRunState.title)]
        }
        return [
            ("queries", MenuBarPresentation.compactCount(runtime.dnsQueryCount)),
            ("cache hits", MenuBarPresentation.compactCount(runtime.dnsCacheHitCount)),
            ("hit rate", cacheHitRateText),
            ("DoH fallbacks", MenuBarPresentation.compactCount(runtime.dnsDoHFallbackCount)),
        ]
    }

    private var cacheHitRateText: String {
        guard runtime.dnsQueryCount > 0 else { return "—" }
        let hitRate = (Double(runtime.dnsCacheHitCount) / Double(runtime.dnsQueryCount)) * 100
        return "\(Int(hitRate.rounded()))%"
    }

    // MARK: - Split DNS entries

    private func dnsEntryEditor(_ entry: Binding<DomainDNSEntry>, id: UUID) -> some View {
        let name = entry.wrappedValue.domain.isEmpty ? "DNS entry" : entry.wrappedValue.domain
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Enable \(name)", isOn: entry.enabled)
                    .accessibilityLabel("Enable \(name)")
                Spacer()
                Button(role: .destructive) {
                    appState.config.dnsEntries.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.wrappedValue.domain.isEmpty ? "Delete DNS entry" : "Delete DNS entry \(name)")
                .help("Delete this DNS entry")
            }
            LabeledContent("Domain") {
                TextField("Domain", text: entry.domain, prompt: Text("corp.example.com"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("DNS domain")
            }
            LabeledContent("DNS Servers") {
                TextField("DNS Servers", text: dnsBinding(for: entry), prompt: Text("Comma separated"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("DNS servers")
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func dnsEntryBinding(id: UUID) -> Binding<DomainDNSEntry>? {
        guard let index = appState.config.dnsEntries.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return $appState.config.dnsEntries[index]
    }

    private func dnsBinding(for entry: Binding<DomainDNSEntry>) -> Binding<String> {
        Binding(
            get: { entry.wrappedValue.servers.joined(separator: ", ") },
            set: { value in
                entry.wrappedValue.servers = value
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    // MARK: - Trusted networks (decision 0058)

    private var trustedNetworksSection: some View {
        let managed = appState.managedTrustedNetworks
        let trust = runtime.networkTrust
        let network = NetworkFingerprint(servers: trust.servers, domains: trust.domains)
        return Section {
            LabeledContent("This network") {
                Text(network.servers.isEmpty
                    ? "No DNS servers reported"
                    : (network.servers + network.domains).joined(separator: ", "))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
            }
            ForEach(managed.entries) { entry in
                trustedNetworkSummary(
                    entry, source: "Managed by your organization",
                    matched: trust.matchedSource == .managed && trust.matchedID == entry.id
                )
            }
            ForEach(appState.importedTrustedNetworks.entries) { entry in
                trustedNetworkSummary(
                    entry, source: "From Cisco Secure Client (\(entry.name))",
                    matched: trust.matchedSource == .cisco && trust.matchedID == entry.id
                )
            }
            ForEach($appState.config.dnsTrustedNetworks) { $entry in
                trustedNetworkRow(
                    $entry,
                    matched: trust.matchedSource == .user && trust.matchedID == entry.id,
                    duplicate: managed.entries.contains {
                        Set($0.dnsServers) == Set(entry.dnsServers) && Set($0.domains) == Set(entry.domains)
                    },
                    ignored: !managed.allowsUserEntries
                )
            }
            HStack(spacing: 8) {
                Button("Trust Current Network") {
                    if let entry = TrustedNetwork.trusting(network) {
                        appState.config.dnsTrustedNetworks.append(entry)
                    }
                }
                .disabled(!managed.allowsUserEntries || network.servers.isEmpty
                    || appState.config.dnsTrustedNetworks.count >= TrustedNetwork.maximumEntries)
                .help("Add an entry for the DNS servers and domains this network reports now.")
                Button("Add Trusted Network") {
                    appState.config.dnsTrustedNetworks.append(TrustedNetwork(name: "", dnsServers: []))
                }
                .disabled(!managed.allowsUserEntries || appState.config.dnsTrustedNetworks.count >= TrustedNetwork.maximumEntries)
                Spacer()
            }
            if !managed.allowsUserEntries {
                SettingsNote("Your organization's configuration profile does not allow your own trusted networks. Only its entries are used.")
            }
            if managed.dropped > 0 {
                SettingsNote("Your organization's configuration profile has \(managed.dropped) trusted network(s) Conduit cannot use.")
            }
            Toggle("Import Cisco Secure Client trusted networks", isOn: $appState.config.dnsImportCiscoTrustedNetworks)
                .disabled(managed.importsCisco != nil)
                .help("Read the trusted network detection settings from Cisco Secure Client's VPN profiles. An imported network "
                    + "is trusted only when its profile pins an HTTPS server's certificate and that server presents it.")
            if let forced = managed.importsCisco {
                SettingsNote("Your organization's configuration profile turns this import \(forced ? "on" : "off").")
            }
            if appState.importedTrustedNetworks.dropped > 0 {
                SettingsNote("Cisco Secure Client has \(appState.importedTrustedNetworks.dropped) profile(s) Conduit cannot use.")
            }
            Toggle("After wake, ask the trusted network's DNS first", isOn: $appState.config.dnsTrustedNetworkDNSFirstAfterWake)
                .disabled(managed.dnsFirstAfterWake != nil)
                .help("On a trusted network with no VPN connected, for 30 seconds after the Mac wakes or changes network, "
                    + "ask the network's DNS server for every name first, and encrypted DNS only when it does not answer.")
            if let forced = managed.dnsFirstAfterWake {
                SettingsNote("Your organization's configuration profile turns this \(forced ? "on" : "off").")
            }
            SettingsNote("For 30 seconds after the Mac wakes or changes network, lookups go unencrypted to the trusted network's DNS server, so DNS recovers in about a second instead of a few seconds of failed lookups.")
            HStack {
                Button("Forget Dismissed Networks") { appState.forgetDismissedNetworks() }
                    .disabled(appState.config.dnsDismissedNetworks.isEmpty)
                    .help("Ask again about the networks you answered Never for This Network.")
                if !appState.config.dnsDismissedNetworks.isEmpty {
                    Text("\(appState.config.dnsDismissedNetworks.count) dismissed").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
        } header: {
            Text("Trusted Networks")
        } footer: {
            SettingsNote("On a trusted network, with no VPN connected, the upstream proxies' and the PAC file's names are asked of the network's own DNS servers instead of being refused. Trust only your organization's own network: a network that copies its DNS servers and domains would be trusted too, unless the entry has an HTTPS probe. A network matches when every DNS server it reports is listed and, if domains are listed, it reports one of them; *.corp.example matches any name under corp.example. With an HTTPS probe, the network is trusted only once that server, reached directly, presents a certificate with one of the listed SHA-256 hashes.")
        }
        .onAppear { appState.refreshManagedTrustedNetworks() }
    }

    private func trustedNetworkSummary(_ entry: TrustedNetwork, source: String, matched: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(entry.name).font(.body.weight(.medium))
                if matched { Text("This network").font(.caption).foregroundStyle(.green) }
                if !entry.enabled { Text("Disabled").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Text(source).font(.caption).foregroundStyle(.secondary)
            }
            Text((entry.dnsServers + entry.domains).joined(separator: ", "))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            if let probe = entry.httpsProbe {
                Text("HTTPS probe: \(probe.host):\(probe.port), \(probe.certificateSHA256.count) pinned certificate(s)")
                    .font(.caption).foregroundStyle(.secondary)
            } else if source.hasPrefix("From Cisco") {
                Text("No pinned HTTPS server: never trusted on its own, only mentioned when Conduit asks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func trustedNetworkRow(_ entry: Binding<TrustedNetwork>, matched: Bool, duplicate: Bool, ignored: Bool) -> some View {
        let problem = entry.wrappedValue.name.isEmpty && entry.wrappedValue.dnsServers.isEmpty ? nil : entry.wrappedValue.problem
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Enabled", isOn: entry.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .accessibilityLabel("Enable trusted network")
                TextField("Name", text: entry.name, prompt: Text("Office"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("Trusted network name")
                if matched { Text("This network").font(.caption).foregroundStyle(.green) }
                if ignored { Text("Ignored by profile").font(.caption).foregroundStyle(.secondary) }
                if duplicate { Text("Also managed").font(.caption).foregroundStyle(.secondary) }
                Button(role: .destructive) {
                    let id = entry.wrappedValue.id
                    appState.config.dnsTrustedNetworks.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove trusted network")
            }
            LabeledContent("DNS Servers") {
                TextField("DNS Servers", text: listBinding(entry.dnsServers), prompt: Text("10.0.0.53, 10.0.1.53"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("Trusted network DNS servers")
            }
            LabeledContent("Domains") {
                TextField("Domains", text: listBinding(entry.domains, normalize: TrustedNetwork.normalizedDomain),
                          prompt: Text("Optional, e.g. corp.example"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("Trusted network domains")
            }
            LabeledContent("HTTPS Probe") {
                HStack {
                    TextField("Host", text: probeBinding(entry, \.host), prompt: Text("Optional, e.g. tnd.corp.example"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .accessibilityLabel("Trusted network HTTPS probe host")
                    TextField("Port", value: probeBinding(entry, \.port), format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .frame(width: 64)
                        .accessibilityLabel("Trusted network HTTPS probe port")
                }
            }
            if entry.wrappedValue.httpsProbe != nil {
                LabeledContent("Certificate SHA-256") {
                    TextField("Certificate SHA-256", text: listBinding(probeBinding(entry, \.certificateSHA256),
                                                                       normalize: TrustedNetworkProbe.normalizedPin),
                              prompt: Text("The leaf certificate's SHA-256, up to 4, comma-separated"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .accessibilityLabel("Trusted network HTTPS probe certificate hashes")
                }
            }
            if let problem {
                FieldProblem(message: "This trusted network cannot be used: \(problem).")
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// One field of the entry's probe. Editing it adds a probe; a probe whose host and pins are cleared is removed.
    private func probeBinding<Value>(_ entry: Binding<TrustedNetwork>, _ field: WritableKeyPath<TrustedNetworkProbe, Value>) -> Binding<Value> {
        Binding(
            get: { (entry.wrappedValue.httpsProbe ?? TrustedNetworkProbe(host: "", certificateSHA256: []))[keyPath: field] },
            set: { value in
                var probe = entry.wrappedValue.httpsProbe ?? TrustedNetworkProbe(host: "", certificateSHA256: [])
                probe[keyPath: field] = value
                probe.host = TrustedNetwork.normalizedDomain(probe.host)
                entry.wrappedValue.httpsProbe = probe.host.isEmpty && probe.certificateSHA256.isEmpty ? nil : probe
            }
        )
    }

    private func listBinding(_ list: Binding<[String]>, normalize: @escaping (String) -> String = { $0 }) -> Binding<String> {
        Binding(
            get: { list.wrappedValue.joined(separator: ", ") },
            set: { value in
                list.wrappedValue = value
                    .split(separator: ",")
                    .map { normalize($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .filter { !$0.isEmpty }
            }
        )
    }

    // MARK: - Intercept rules

    private var interceptRules: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Intercept Rules")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Menu {
                    Button("Cursor (*.cursor.sh, *.cursorapi.com)") {
                        addCursorPresetRules()
                    }
                    Divider()
                    Button("Add Custom Rule") {
                        appState.config.dnsInterceptRules.append(
                            DNSInterceptRule(pattern: "*.example.com", interceptIP: appState.config.transparentProxyIP)
                        )
                    }
                } label: {
                    Label("Add", systemImage: "plus.circle")
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if appState.config.dnsInterceptRules.isEmpty {
                Text("No intercept rules. Add a preset or custom rule above.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 6) {
                    ForEach($appState.config.dnsInterceptRules) { $rule in
                        interceptRuleRow($rule)
                    }
                }
            }
        }
    }

    /// One intercept rule, with its own validation state.
    ///
    /// A pattern that derives to an unusable domain is caught at the config
    /// boundary (#68), but a rejection the user only meets as "Configuration
    /// problem: …" in the banner does not tell them which of several rows to
    /// fix. The validators called here are the same ones the boundary uses.
    @ViewBuilder
    private func interceptRuleRow(_ rule: Binding<DNSInterceptRule>) -> some View {
        let patternProblem = Self.interceptPatternProblem(rule.wrappedValue)
        // IPv4 only, same as the config boundary, and for the same reason:
        // `DNSWireFormat.synthesizeDirectResponse` builds an A record and
        // nothing else, so an IPv6 target is answered SERVFAIL and the domain
        // resolves in neither family.
        let ipIsValid = IPAddressSyntax.isIPv4(rule.wrappedValue.interceptIP)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Toggle("", isOn: rule.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                TextField("Pattern", text: rule.pattern, prompt: Text("*.example.com"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minWidth: 160)
                    .modifier(InvalidFieldHighlight(isInvalid: patternProblem != nil))
                    .accessibilityLabel("Intercept pattern")
                Text("→")
                    .foregroundStyle(.tertiary)
                TextField("IP", text: rule.interceptIP, prompt: Text("127.44.3.0"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 120)
                    .modifier(InvalidFieldHighlight(isInvalid: !ipIsValid))
                    .accessibilityLabel("Intercept IP address")
                Button {
                    let id = rule.wrappedValue.id
                    appState.config.dnsInterceptRules.removeAll { $0.id == id }
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove intercept rule")
            }

            if let patternProblem {
                FieldProblem(message: patternProblem.localizedDescription)
            }
            if !ipIsValid {
                FieldProblem(
                    message: "'\(rule.wrappedValue.interceptIP)' is not a usable intercept target. "
                        + "Intercept answers are synthesized as A records, so this has to be an "
                        + "IPv4 literal such as 127.44.3.0."
                )
            }
        }
    }

    private func addCursorPresetRules() {
        let ip = appState.config.transparentProxyIP
        let existing = Set(appState.config.dnsInterceptRules.map { $0.pattern.lowercased() })
        let presets = ["*.cursor.sh", "*.cursorapi.com"]
        for pattern in presets where !existing.contains(pattern) {
            appState.config.dnsInterceptRules.append(
                DNSInterceptRule(pattern: pattern, interceptIP: ip)
            )
        }
    }

    // MARK: - Validators (shared with the config boundary)

    /// Whether the intercept-rule editor is rendered. It is the set of configs
    /// in which `ProxyConfig.validate()` can report a rule problem — every
    /// config with rules — plus the on-state, where the "Add" menu has to live
    /// even before the first rule exists.
    static func interceptRulesAreShown(in config: ProxyConfig) -> Bool {
        config.transparentProxyEnabled || !config.dnsInterceptRules.isEmpty
    }

    /// The field new rules are pre-seeded from. Same check as the boundary,
    /// and `nil` whenever the boundary is silent — which includes the feature
    /// being off, when the field is not rendered at all.
    static func transparentProxyIPProblem(_ config: ProxyConfig) -> String? {
        guard config.transparentProxyEnabled,
              !IPAddressSyntax.isIPv4(config.transparentProxyIP) else { return nil }
        return "'\(config.transparentProxyIP)' is not a usable intercept target. "
            + "New rules copy this address, and intercept answers are synthesized as "
            + "A records, so this has to be an IPv4 literal such as 127.44.3.0."
    }

    /// The pattern is validated through its **derived** resolver domain, the
    /// same string `ProxyConfig.validate()` checks and the same one that
    /// becomes `/etc/resolver/<domain>` — so the leading `*.` a user is
    /// supposed to type never reads as an error.
    ///
    /// An empty field reports nothing: a row the user has only just added is
    /// not yet a mistake, and flagging it while they are still typing the
    /// first character is noise. `ProxyConfig.validate()` skips an empty
    /// pattern for the same reason, so a clean row here is also a clean save.
    /// A non-empty pattern deriving to an empty domain (`*`) is flagged by
    /// both.
    static func interceptPatternProblem(_ rule: DNSInterceptRule) -> DomainNameError? {
        guard !rule.pattern.isEmpty else { return nil }
        do {
            try DomainNameSyntax.validate(rule.resolverDomain)
            return nil
        } catch {
            return error
        }
    }
}
