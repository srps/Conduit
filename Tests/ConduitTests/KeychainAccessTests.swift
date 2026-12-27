// SPDX-License-Identifier: Apache-2.0
import Foundation
import Security
import XCTest
@testable import PlatformMac
@testable import ProxyKernel

final class KeychainAccessTests: XCTestCase {

    func testKeychainStoreErrorDescriptions() {
        let errors: [KeychainStoreError] = [
            .unexpectedStatus(errSecAuthFailed),
            .invalidData
        ]
        for error in errors {
            XCTAssertNotNil(error.errorDescription)
            XCTAssertFalse(error.errorDescription!.isEmpty)
        }
    }

    func testKeychainStoreUsesAfterFirstUnlockThisDeviceOnly() {
        XCTAssertEqual(
            KeychainStore.accessibleAttribute as String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
    }

    func testCredentialManagerErrorDescription() {
        let error = CredentialManagerError.missingCredentials
        XCTAssertNotNil(error.errorDescription)
    }

    func testReplacementRefusalKeepsLastUsableItem() throws {
        let account = "synthetic"
        let item = FakeKeychainItem(account: account)
        let store = KeychainStore(items: item.items)
        let original = SecretBytes.repeating(1, count: 16)
        let replacement = SecretBytes.repeating(2, count: 16)
        XCTAssertFalse(try store.exists(account: account))
        try store.save(secret: original, account: account)
        XCTAssertTrue(try store.exists(account: account))

        item.writeFailure = errSecAuthFailed
        XCTAssertThrowsError(try store.save(secret: replacement, account: account)) { error in
            XCTAssertEqual(error.credentialReadFailureReason, "denied")
        }
        XCTAssertTrue(try store.load(account: account) == original,
                      "Update the existing Keychain item in place. A refused save must preserve the previous password (#473).")
        item.writeFailure = nil
        try store.save(secret: replacement, account: account)
        XCTAssertTrue(try store.load(account: account) == replacement)
        XCTAssertEqual(item.addCount, 1, "Only an absent item can be inserted (#473).")
        XCTAssertEqual(item.deleteCount, 0)
        try store.delete(account: account)
        XCTAssertFalse(try store.exists(account: account))
        XCTAssertEqual(item.deleteCount, 1)
    }

    func testMissingItemInsertionFailureIsReturnedToCaller() throws {
        let item = FakeKeychainItem(account: "synthetic")
        let store = KeychainStore(items: item.items)
        item.writeFailure = errSecDuplicateItem
        XCTAssertThrowsError(try store.save(secret: .repeating(1, count: 16), account: "synthetic")) { error in
            guard case KeychainStoreError.unexpectedStatus(errSecDuplicateItem) = error else {
                return XCTFail("Report an insertion race without deleting or overwriting another writer's item (#473).")
            }
        }
        XCTAssertEqual(item.addCount, 1)
        XCTAssertEqual(item.deleteCount, 0)
    }

    func testCredentialManagerScopesSavedItemsToTheFullIdentity() throws {
        let manager = CredentialManager(identityProvider: { ("", "", "") }, store: InMemorySecretStore())
        let config = ProxyConfig.testFixture()
        let original = SecretBytes.repeating(1, count: 16)
        try manager.saveHash(original, for: config)
        for field in [\ProxyConfig.username, \.domain, \.profileName] {
            var other = config
            other[keyPath: field] += "-other"
            XCTAssertThrowsError(try manager.loadCredentials(for: other)) { error in
                guard case CredentialManagerError.missingCredentials = error else {
                    return XCTFail("Each identity component must select a separate saved item (#473).")
                }
            }
        }
        XCTAssertTrue(try manager.loadCredentials(for: config).ntHash == original)
    }

    func testFailedLookupIsDistinctFromMissingWithoutReadingThePayload() throws {
        let store = InMemorySecretStore()
        let manager = CredentialManager(identityProvider: { ("", "", "") }, store: store)
        let config = ProxyConfig.testFixture()
        XCTAssertEqual(manager.savedCredentialStatus(for: config), .missing)
        try manager.saveHash(.repeating(1, count: 16), for: config)
        store.existenceFailure = KeychainStoreError.unexpectedStatus(errSecInteractionNotAllowed)
        XCTAssertEqual(manager.savedCredentialStatus(for: config), .unavailable(reason: "interaction_not_allowed"))
        store.existenceFailure = nil
        XCTAssertEqual(manager.savedCredentialStatus(for: config), .saved)
        XCTAssertEqual(store.loads, 0)
    }

    func testProxyCredentialsCodableRoundTrip() throws {
        let original = ProxyCredentials(
            username: "testuser",
            domain: "EMEA",
            workstation: "MACBOOK",
            ntHash: SecretBytes.repeating(0x42, count: 16)
        )
        let envelope = try original.keychainData()
        let decoded = try ProxyCredentials(keychainPayload: envelope)
        XCTAssertEqual(decoded.username, original.username)
        XCTAssertEqual(decoded.domain, original.domain)
        XCTAssertEqual(decoded.workstation, original.workstation)
        // SecretBytes is Equatable (constant-time); compares by content.
        XCTAssertEqual(decoded.ntHash, original.ntHash)
    }
}
