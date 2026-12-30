// SPDX-License-Identifier: Apache-2.0
// Adds, reads or deletes one login Keychain entry the way `KeychainStore` does, for lab.py.
// A read never raises the access prompt: macOS answers `needs-approval` instead. No secret is printed.
import Foundation
import Security

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: keychain-entry add|read|delete SERVICE ACCOUNT (add reads the secret on stdin)\n".utf8))
    exit(64)
}
let match: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: args[2], kSecAttrAccount: args[3]]

func finish(_ status: OSStatus) -> Never {
    switch status {
    case errSecSuccess: print("ok")
    case errSecItemNotFound: print("not-found")
    case errSecInteractionNotAllowed, errSecAuthFailed: print("needs-approval")
    default: print("status=\(status)")
    }
    exit(status == errSecSuccess ? 0 : 1)
}

let quiet = SecKeychainSetUserInteractionAllowed(false)
guard quiet == errSecSuccess else { finish(quiet) }

switch args[1] {
case "add":
    var item = match
    item[kSecValueData] = FileHandle.standardInput.readDataToEndOfFile()
    item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    finish(SecItemAdd(item as CFDictionary, nil))
case "read":
    var query = match
    query[kSecReturnData] = true
    var found: CFTypeRef?
    finish(SecItemCopyMatching(query as CFDictionary, &found))
case "delete":
    finish(SecItemDelete(match as CFDictionary))
default:
    exit(64)
}
