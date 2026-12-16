import Foundation
import LocalAuthentication
import Security
import Synchronization

/// The settings window and the request builder address the same local
/// generic password. Never put a credential in preferences or telemetry.
package enum DeepSeekKeychain {
    static let account = "DEEPSEEK_API_KEY"
    private static let cache = Mutex<[String: String]>([:])

    private static func match(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "ProjectMach", kSecAttrAccount: account]
    }

    private static func lookup(_ account: String, returning result: CFString) -> CFTypeRef? {
        let auth = LAContext()
        auth.interactionNotAllowed = true
        var query = match(account)
        query[kSecUseAuthenticationContext] = auth
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[result] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item
    }

    /// Verify that the stored key is actually readable by this process, without
    /// returning the secret to the UI.
    package static func isConfigured() -> Bool {
        read(account: account) != nil
    }

    package static func hasUnreadableEntry() -> Bool {
        lookup(account, returning: kSecReturnAttributes) != nil && read(account: account) == nil
    }

    static func read(account: String) -> String? {
        if let cached = cache.withLock({ $0[account] }) { return cached }
        guard let data = lookup(account, returning: kSecReturnData) as? Data,
              let key = sanitized(String(data: data, encoding: .utf8)) else { return nil }
        cache.withLock { $0[account] = key }
        return key
    }

    static func sanitized(_ input: String?) -> String? {
        guard let key = input?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
              key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else { return nil }
        return key
    }

    /// Only a user-initiated save can request authorization to change a key.
    /// Update the existing entry in place so a failed save leaves it intact.
    package static func save(_ key: String) throws {
        guard let token = sanitized(key) else { throw SaveError.invalidValue }
        let query = match(account)
        let data = Data(token.utf8)
        var attributes = query
        attributes[kSecValueData] = data
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if status == errSecAuthFailed || status == errSecInteractionNotAllowed {
                SecItemDelete(query as CFDictionary)
                status = SecItemAdd(attributes as CFDictionary, nil)
            }
        }
        guard status == errSecSuccess else { throw SaveError.failure(status) }
        cache.withLock { $0[account] = token }
    }

    private enum SaveError: LocalizedError {
        case invalidValue
        case failure(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidValue: return "Enter an API key without spaces or line breaks."
            case .failure(errSecUserCanceled): return "Keychain access was canceled."
            case .failure(let status): return "Couldn’t save the key in Keychain (\(status))."
            }
        }
    }
}
