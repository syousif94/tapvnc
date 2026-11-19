import Foundation
import Security

/// Minimal generic-password Keychain wrapper. One item per host, keyed by the host's UUID.
enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "RemoteDesk"

    private static func query(_ id: Host.ID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    static func password(for id: Host.ID) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setPassword(_ password: String, for id: Host.ID) -> Bool {
        let data = Data(password.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query(id) as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var add = query(id)
        add[kSecValueData as String] = data
        // Only readable while unlocked, and never migrates to backups/other devices.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword(for id: Host.ID) {
        SecItemDelete(query(id) as CFDictionary)
    }
}
