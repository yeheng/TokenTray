import Foundation
import Security

protocol CredentialStore: Sendable {
    func read(_ account: String) throws -> String?
    func write(_ account: String, _ value: String) -> Bool
    func delete(_ account: String) -> Bool
}

struct EncryptedStore: CredentialStore {
    func read(_ account: String) throws -> String? {
        guard let pointer = tm_credential_read(account) else { throw CocoaError(.fileReadCorruptFile) }
        defer { tm_string_free(pointer) }
        return pointer.pointee == 0 ? nil : String(cString: pointer)
    }

    func write(_ account: String, _ value: String) -> Bool {
        tm_credential_write(account, value)
    }

    func delete(_ account: String) -> Bool {
        tm_credential_write(account, nil)
    }
}

// Only called after the user explicitly requests an import for an existing source.
enum LegacyImport {
    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.tokentray.app",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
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
