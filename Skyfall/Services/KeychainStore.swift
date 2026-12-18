import Foundation
import Security

/// Thin wrapper around the login Keychain for API keys and custom header values.
///
/// All queries use `kSecUseAuthenticationUIFail`: if an item was created by a build with a
/// different code signature, Skyfall treats it as unavailable instead of blocking launch with a
/// system password prompt. Rebuilding with a stable Apple Developer ID identity keeps items
/// accessible across updates.
struct KeychainStore: Sendable {
    static let service = "io.github.joshdeanski.skyfall.secrets"

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail as String
        ]
    }

    func read(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func save(_ value: String, account: String) -> Bool {
        guard !value.isEmpty else {
            delete(account: account)
            return true
        }
        guard let data = value.data(using: .utf8) else { return false }
        let query = baseQuery(account: account)
        let attributes: [String: Any] = [kSecValueData as String: data]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecAttrLabel as String] = "Skyfall"
        addQuery[kSecAttrDescription as String] = "API key for Skyfall"
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        return addStatus == errSecSuccess
    }

    func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}
