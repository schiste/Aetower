import Foundation
import Security

/// Minimal wrapper over the macOS Keychain for storing secrets that must never
/// touch UserDefaults. Values live as generic passwords under a fixed service,
/// keyed by account.
public enum KeychainHelper {
    private static let service = "com.aeptus.aetower"

    /// Keychain account under which the VirusTotal API key is stored.
    public static let binaryReputationAccount = "binaryReputation"
    /// Keychain account under which the optional GitHub project-provider token is stored.
    public static let githubProviderTokenAccount = "githubProviderToken"
    /// Keychain account under which the optional Cloudflare project-provider token is stored.
    public static let cloudflareProviderTokenAccount = "cloudflareProviderToken"

    /// Store (or overwrite) a secret for `account`. Passing an empty string
    /// deletes the item. Returns true on success.
    @discardableResult
    public static func store(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return delete(account: account)
        }
        guard let data = trimmed.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        // A locked Keychain or failed replacement must leave the original intact.
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        let insert = query.merging(attributes) { _, value in value }
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    /// Retrieve the secret for `account`, or nil if absent.
    public static func retrieve(account: String) -> String? {
        do {
            return try checkedValue(account: account)
        } catch {
            NSLog("Aetower could not read a Keychain item.")
            return nil
        }
    }

    private struct ReadError: Error {}

    static func checkedValue(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
            let data = result as? Data,
            let value = String(data: data, encoding: .utf8)
        else {
            throw ReadError()
        }
        return value
    }

    /// Delete the secret for `account`. Returns true if removed or already absent.
    @discardableResult
    public static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Whether a non-empty secret exists for `account`.
    public static func exists(account: String) -> Bool {
        retrieve(account: account)?.isEmpty == false
    }
}
