import Foundation
import Security

/// What the iOS app and its on-device helper need to agree on. The helper is a separate app
/// because iOS suspends GhostMac as soon as another app comes to the front.
public enum PhoneAgentLink {
    public static let port: UInt16 = 7822
    public static let baseURL = "http://127.0.0.1:7822"
    public static let appBundleID = "com.ghostmac.ios"
    public static let launchURL = URL(string: "ghostmac-helper://start")!

    private static let service = "com.ghostmac.phone-helper"
    private static let groupSuffix = "com.ghostmac.shared"

    public static var apiKey: String {
        get { read("gemini-api-key") ?? "" }
        set { write("gemini-api-key", newValue) }
    }

    /// Shared secret that stops other apps on the phone from using the helper.
    public static func token() -> String {
        if let saved = read("token"), !saved.isEmpty { return saved }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
        let fresh = bytes.map { String(format: "%02x", $0) }.joined()
        write("token", fresh)
        return read("token") ?? ""
    }

    /// The team prefix differs between builds, so take it from an item the system files for us.
    private static let accessGroup: String? = {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service + ".probe",
            kSecAttrAccount as String: "probe",
            kSecReturnAttributes as String: true
        ]
        var result: AnyObject?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            status = SecItemAdd(query as CFDictionary, &result)
        }
        guard status == errSecSuccess,
              let group = (result as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
              let prefix = group.split(separator: ".").first else { return nil }
        return "\(prefix).\(groupSuffix)"
    }()

    private static func query(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func read(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ account: String, _ value: String) {
        let base = query(account)
        guard !value.isEmpty else {
            SecItemDelete(base as CFDictionary)
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        if SecItemUpdate(base as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            SecItemAdd(base.merging(attributes) { $1 } as CFDictionary, nil)
        }
    }
}
