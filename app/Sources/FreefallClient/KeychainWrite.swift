import Foundation
import Security

public enum KeychainWrite {
    public static func save(update: () -> OSStatus, insert: () -> OSStatus) -> Bool {
        let status = update()
        if status == errSecItemNotFound { return insert() == errSecSuccess }
        return status == errSecSuccess
    }
}

/// API keys live in the login Keychain as generic passwords (service
/// `ai.freefall.app`, account = the env var name). They are never read back
/// into the UI, only "Saved in Keychain", and never written to files.
/// `FREEFALL_KEYCHAIN_SERVICE` points tests at a throwaway service.
public enum KeychainStore {
    public static var service = ProcessInfo.processInfo.environment["FREEFALL_KEYCHAIN_SERVICE"] ?? "ai.freefall.app"

    @discardableResult
    public static func save(_ value: String, account: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: account]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
                                         kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked]
        let saved = KeychainWrite.save(
            update: { SecItemUpdate(query as CFDictionary, attributes as CFDictionary) },
            insert: { SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) }
        )
        remembered.set(saved ? value : nil, for: account)
        return saved
    }

    /// Keys read since launch, in memory only. macOS can ask for the login
    /// password on every read (after an update, or after "Allow" instead of
    /// "Always Allow"), and a key is read for each spoken reply.
    private static let remembered = Remembered()

    final class Remembered: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        private func id(_ account: String) -> String { KeychainStore.service + "/" + account }
        func get(_ account: String) -> String? { lock.withLock { values[id(account)] } }
        func set(_ value: String?, for account: String) { lock.withLock { values[id(account)] = value } }
    }

    /// Only for handing the key to the brain process the app starts; never shown in the UI.
    public static func read(account: String) -> String? {
        if let known = remembered.get(account) { return known }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let value = String(data: d, encoding: .utf8)
        remembered.set(value, for: account)
        return value
    }

    public static func has(account: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnAttributes as String: true]
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func delete(account: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        remembered.set(nil, for: account)
        return SecItemDelete(q as CFDictionary) == errSecSuccess
    }

    /// The account names saved under this app's service (never the values).
    public static func accounts() -> [String] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    /// The keys for `accounts` that are saved, as env var name -> value.
    public static func keys(for accounts: [String], read: (String) -> String? = KeychainStore.read) -> [String: String] {
        var out: [String: String] = [:]
        for a in accounts { if let v = read(a), !v.isEmpty { out[a] = v } }
        return out
    }
}
