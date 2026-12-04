import Foundation
import LocalAuthentication
import Security

public struct VaultItem: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var label: String
    public var username: String
    public var secret: String

    public init(id: UUID = UUID(), label: String, username: String = "", secret: String = "") {
        self.id = id
        self.label = label
        self.username = username
        self.secret = secret
    }
}

public enum BiometricAuth {
    public static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return true
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}

public enum KeychainVault {
    private static let service = "com.ghostmac.vault"
    private static let account = "saved-credentials-v1"

    public static func loadItems() -> [VaultItem] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let items = try? JSONDecoder().decode([VaultItem].self, from: data) else {
            return []
        }
        return items
    }

    @discardableResult
    public static func saveItems(_ items: [VaultItem]) -> Bool {
        guard let data = try? JSONEncoder().encode(items) else { return false }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }
}
