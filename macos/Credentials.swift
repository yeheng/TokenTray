import Foundation
import Security

protocol CredentialStore: Sendable {
    func read(_ account: String) -> String?
    func write(_ account: String, _ value: String) -> Bool
    func delete(_ account: String) -> Bool
}

struct KeychainStore: CredentialStore {
    private static let service = "local.tokentray.app"

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    func read(_ account: String) -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ account: String, _ value: String) -> Bool {
        let data = Data(value.utf8)
        let query = query(account)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    func delete(_ account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

final class MemoryStore: CredentialStore, @unchecked Sendable {
    private var values: [String: String] = [:]
    private let lock = NSLock()

    func read(_ account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func write(_ account: String, _ value: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        values[account] = value
        return true
    }

    func delete(_ account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: account)
        return true
    }
}
