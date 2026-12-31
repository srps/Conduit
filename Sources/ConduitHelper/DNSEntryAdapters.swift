// SPDX-License-Identifier: Apache-2.0
import Foundation
import ConduitShared
import HelperSupport
import ProxyKernel
import SystemConfiguration

/// The helper's own store session. Root only. The helper's loop calls it, and the expiry watchdog calls `removeOwnKey`;
/// the session is reached only under `lock`.
final class SCDynamicStoreDNSEntryStore: DNSEntryStore, @unchecked Sendable {
    private static var ownKey: CFString { "State:/Network/Service/\(HelperConstants.dnsEntryServiceID)/DNS" as CFString }
    private static let notificationPatterns = ["State:/Network/Service/[^/]+/DNS", "State:/Network/Service/[^/]+/IPv4"]
    private static let notificationKeys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"]

    private let queue = DispatchQueue(label: "io.github.srps.Conduit.Helper.dns-entry.store")
    private let changed: @Sendable () -> Void
    private let lock = NSLock()
    private var _store: SCDynamicStore?
    private var _openFailed = false

    /// `changed` runs on a private queue for every notification, the store's own key's included.
    init(changed: @escaping @Sendable () -> Void) {
        self.changed = changed
        open()
    }

    private func open() {
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        let options = [kSCDynamicStoreUseSessionKeys: kCFBooleanTrue] as CFDictionary
        guard let created = SCDynamicStoreCreateWithOptions(
            nil, "io.github.srps.Conduit.Helper.dns-entry" as CFString, options,
            { _, _, info in
                guard let info else { return }
                Unmanaged<SCDynamicStoreDNSEntryStore>.fromOpaque(info).takeUnretainedValue().changed()
            },
            &context
        ) else {
            let failure = Self.lastError
            let first = lock.withLock { () -> Bool in
                defer { _openFailed = true }
                return !_openFailed
            }
            if first { HelperLog.error("dns-entry: SCDynamicStoreCreateWithOptions failed: \(failure); tried again at each reading") }
            return
        }
        if !SCDynamicStoreSetNotificationKeys(created, Self.notificationKeys as CFArray, Self.notificationPatterns as CFArray) {
            HelperLog.error("dns-entry: notification keys not set: \(Self.lastError); only the ticks re-read the store")
        }
        if !SCDynamicStoreSetDispatchQueue(created, queue) {
            HelperLog.error("dns-entry: notifications not scheduled: \(Self.lastError); only the ticks re-read the store")
        }
        lock.withLock {
            _store = created
            _openFailed = false
        }
    }

    func closeSession() {
        let closing = lock.withLock { () -> SCDynamicStore? in
            defer { _store = nil }
            return _store
        }
        if let closing { SCDynamicStoreSetDispatchQueue(closing, nil) }
        open()
    }

    /// Each call on the session, and the error it leaves for this thread, under the lock.
    private func withStore<T>(orElse fallback: T, _ body: (SCDynamicStore) -> T) -> T {
        lock.withLock { _store.map(body) ?? fallback }
    }

    private enum Read {
        case absent
        case unreadable(String)
        case value([String: Any])
    }

    private func read(_ key: String) -> Read {
        withStore(orElse: .unreadable("no session")) { store in
            guard let copied = SCDynamicStoreCopyValue(store, key as CFString) else {
                let status = SCError()
                return status == kSCStatusNoKey ? .absent : .unreadable(String(cString: SCErrorString(status)))
            }
            return (copied as? [String: Any]).map(Read.value) ?? .unreadable("not a dictionary")
        }
    }

    func dns(service: String) -> DNSEntryVPNRead {
        switch read("State:/Network/Service/\(service)/DNS") {
        case .absent: .absent
        case .unreadable(let reason): .unreadable(reason)
        case .value(let raw): .value(raw.compactMapValues(DNSEntryPropertyList.value))
        }
    }

    func networkServers() -> DNSEntryNetworkServers {
        var service: String?
        for family in ["IPv4", "IPv6"] where service == nil {
            switch read("State:/Network/Global/\(family)") {
            case .absent: continue
            case .unreadable(let reason): return .unreadable(reason)
            case .value(let global): service = global["PrimaryService"] as? String
            }
        }
        guard let service else { return .servers([]) }
        for domain in ["Setup:", "State:"] {
            switch read("\(domain)/Network/Service/\(service)/DNS") {
            case .absent: continue
            case .unreadable(let reason): return .unreadable(reason)
            case .value(let dns):
                let servers = DNSFailoverServers.usable(dns["ServerAddresses"] as? [String] ?? [])
                if !servers.isEmpty { return .servers(servers) }
            }
        }
        return .servers([])
    }

    /// Every reading of the network starts here, so a session that could not be opened is tried again here.
    func primary() -> DNSEntryPrimary {
        if lock.withLock({ _store == nil }) { open() }
        return switch read("State:/Network/Global/IPv4") {
        case .absent: .none
        case .unreadable(let reason): .unreadable(reason)
        case .value(let global): (global["PrimaryService"] as? String).map { kind(of: $0) } ?? .none
        }
    }

    private func kind(of service: String) -> DNSEntryPrimary {
        switch read("State:/Network/Service/\(service)/IPv4") {
        case .absent: .service(service)
        case .unreadable(let reason): .unreadable(reason)
        case .value(let ipv4): (ipv4["OverridePrimary"] as? NSNumber)?.intValue == 1 ? .fullTunnel(service) : .service(service)
        }
    }

    func ownKeyState() -> DNSEntryKeyState {
        withStore(orElse: .unreadable("no session")) { store in
            if SCDynamicStoreCopyValue(store, Self.ownKey) != nil { return .present }
            let status = SCError()
            return status == kSCStatusNoKey ? .absent : .unreadable(String(cString: SCErrorString(status)))
        }
    }

    func publishOwnKey(_ value: [String: DNSEntryValue]) -> DNSEntryPublishResult {
        let dictionary = value.mapValues(DNSEntryPropertyList.object) as NSDictionary
        return withStore(orElse: .failed) { store in
            if SCDynamicStoreAddTemporaryValue(store, Self.ownKey, dictionary) { return .added }
            let status = SCError()
            if status == kSCStatusKeyExists { return .collision }
            HelperLog.error("dns-entry: SCDynamicStoreAddTemporaryValue failed: \(String(cString: SCErrorString(status)))")
            return .failed
        }
    }

    /// Also called by the expiry watchdog, off the helper's loop.
    func removeOwnKey() -> Bool {
        withStore(orElse: false) { store in
            guard SCDynamicStoreRemoveValue(store, Self.ownKey) else {
                if SCError() == kSCStatusNoKey { return true }
                HelperLog.error("dns-entry: SCDynamicStoreRemoveValue failed: \(Self.lastError)")
                return false
            }
            return true
        }
    }

    private static var lastError: String {
        String(cString: SCErrorString(SCError()))
    }
}

/// Withdraws the published key at its deadline even while a command holds the helper's loop, between the loop's steps;
/// the loop's next step learns of it and reports the withdrawal.
enum DNSEntryWatchdog {
    static let intervalMilliseconds: UInt32 = 250

    static func start(expiry: DNSEntryExpiry, store: SCDynamicStoreDNSEntryStore) {
        let thread = Thread {
            var refusing = false
            while true {
                usleep(intervalMilliseconds * 1_000)
                let removed = expiry.expire(now: DispatchTime.now().uptimeNanoseconds) { store.removeOwnKey() }
                switch removed {
                case true?:
                    HelperLog.warning("dns-entry expired: no confirmed answer within "
                        + "\(DNSEntryPublisher.unverifiedSecondsToWithdraw) s while the helper was busy; key removed")
                case false?:
                    if !refusing {
                        HelperLog.error("dns-entry expired: the store refused the removal; "
                            + "retried every \(intervalMilliseconds) ms")
                    }
                case nil:
                    break
                }
                refusing = removed == false
            }
        }
        thread.name = "dns-entry-expiry"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
}

enum DNSEntryPropertyList {
    static func value(_ item: Any) -> DNSEntryValue? {
        if let string = item as? String { return .string(string) }
        if let number = item as? NSNumber { return scalar(number) }
        if let array = item as? [Any] {
            if let strings = array as? [String] { return .strings(strings) }
            var numbers: [Int] = []
            for element in array {
                guard let number = element as? NSNumber, case .number(let integer)? = scalar(number) else { return nil }
                numbers.append(integer)
            }
            return .numbers(numbers)
        }
        return nil
    }

    private static func scalar(_ number: NSNumber) -> DNSEntryValue? {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
        guard !CFNumberIsFloatType(number) else { return nil }
        return .number(number.intValue)
    }

    static func object(_ value: DNSEntryValue) -> Any {
        switch value {
        case .string(let string): return string as NSString
        case .number(let number): return NSNumber(value: number)
        case .bool(let bool): return bool ? kCFBooleanTrue as Any : kCFBooleanFalse as Any
        case .strings(let strings): return strings as NSArray
        case .numbers(let numbers): return numbers.map { NSNumber(value: $0) } as NSArray
        }
    }
}
