// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel
import Security

package enum KeychainStoreError: Error, LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidData

    package var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed with status \(status)."
        case .invalidData:
            return "Keychain returned invalid data."
        }
    }
}

extension KeychainStoreError: CredentialReadFailureDescribing {
    /// `errSecUserCanceled` is the user dismissing the access prompt and
    /// `errSecAuthFailed` the user refusing it (or a wrong keychain
    /// password); both need the user, so both are `denied`.
    /// `errSecInteractionNotAllowed` is a prompt that could not be shown:
    /// a locked keychain, or a session with no UI.
    package var credentialReadFailureReason: String {
        switch self {
        case .unexpectedStatus(let status):
            switch status {
            case errSecItemNotFound: return "not_found"
            case errSecUserCanceled, errSecAuthFailed: return "denied"
            case errSecInteractionNotAllowed: return "interaction_not_allowed"
            default: return "status=\(status)"
            }
        case .invalidData:
            return "invalid_payload"
        }
    }
}

package struct KeychainStore: SecretStore {
    /// Keep every item operation on the same backend. A test of replacement
    /// must never execute even a lookup or a delete on the login Keychain.
    struct Items: Sendable {
        let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        let add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let delete: @Sendable (CFDictionary) -> OSStatus
    }

    private let items: Items

    package init() {
        self.init(items: Items(update: SecItemUpdate, add: SecItemAdd, copyMatching: SecItemCopyMatching, delete: SecItemDelete))
    }

    init(items: Items) { self.items = items }

    private func key(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.srps.Conduit",
         kSecAttrAccount as String: account]
    }

    package static var accessibleAttribute: CFString {
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }

    /// Persist an opaque envelope of bytes at the given account key.
    ///
    /// The parameter is `SecretBytes` rather than
    /// raw `Data` so the call site is marked "this is sensitive" at
    /// the type level, and the in-memory lifetime of the bytes is
    /// bounded by SecretBytes's zero-on-deinit. The bytes are materialised
    /// briefly as `Data` via `withUnsafeBytes` here because Security
    /// framework's `kSecValueData` attribute requires `Data` (or
    /// CFData) — the intermediate copy is scoped to the CFDictionary
    /// construction below and released at the end of this method.
    ///
    /// The secret is also Keychain-encrypted at rest per
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
    package func save(secret: SecretBytes, account: String) throws {
        let match = key(account)
        let status: OSStatus = secret.withUnsafeBytes { bytes in
            let data = Data(bytes)
            // Replace only the payload, preserving the existing item's access
            // controls. Never delete a usable value to make room for a new one.
            let update = items.update(match as CFDictionary, [kSecValueData: data] as CFDictionary)
            guard update == errSecItemNotFound else { return update }
            var newItem = match
            newItem[kSecValueData as String] = data
            newItem[kSecAttrAccessible as String] = Self.accessibleAttribute
            return items.add(newItem as CFDictionary, nil)
        }

        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }

    /// Load the opaque envelope at the given account key, or `nil` if
    /// absent. The returned `SecretBytes` wraps the Keychain-provided
    /// data immediately; the intermediate `Data` (produced by
    /// `SecItemCopyMatching`) is released at the end of this method.
    package func load(account: String) throws -> SecretBytes? {
        var query = key(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = items.copyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
        guard let data = item as? Data else {
            throw KeychainStoreError.invalidData
        }
        return SecretBytes(data)
    }

    package func exists(account: String) throws -> Bool {
        var query = key(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = items.copyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
        return true
    }

    package func delete(account: String) throws {
        let status = items.delete(key(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.unexpectedStatus(status)
        }
    }
}

/// What `CredentialManager` keeps secrets in. `KeychainStore` is the
/// production store; a host over a fake machine injects an in-memory one so
/// its credential controls never touch the login Keychain entries the
/// installed app relies on.
package protocol SecretStore: Sendable {
    func save(secret: SecretBytes, account: String) throws
    func load(account: String) throws -> SecretBytes?
    func exists(account: String) throws -> Bool
    func delete(account: String) throws
}
