import Foundation
import Security

public enum KeychainWrite {
    public static func save(update: () -> OSStatus, insert: () -> OSStatus) -> Bool {
        let status = update()
        if status == errSecItemNotFound { return insert() == errSecSuccess }
        return status == errSecSuccess
    }
}

/// API keys live in the login Keychain in ONE generic password (service `ai.freefall.app`, account
/// `freefall-keys`): a JSON object of env var name -> key. macOS asks for the login password once per item
/// whenever the app's build changes (an app without an Apple team is known by its build), so one item means one
/// prompt per update instead of one per key (2026-12-21: three prompts on every install). The item's generic
/// attribute lists the names, never the values, so "is it saved?" reads attributes only and never prompts.
/// Keys saved by older builds (one item per key) are moved in on first read. Keys are never read back into the
/// UI, only "Saved in Keychain", and never written to files. `FREEFALL_KEYCHAIN_SERVICE` points tests at a
/// throwaway service.
public enum KeychainStore {
    public static var service = ProcessInfo.processInfo.environment["FREEFALL_KEYCHAIN_SERVICE"] ?? "ai.freefall.app"
    public static let bundleAccount = "freefall-keys"

    @discardableResult
    public static func save(_ value: String, account: String) -> Bool { Items(service: service).save(value, account: account) }

    /// Only for handing the key to the brain process the app starts; never shown in the UI.
    public static func read(account: String) -> String? { Items(service: service).read(account) }

    /// Attributes only: never asks for the password.
    public static func has(account: String) -> Bool { Items(service: service).has(account) }

    @discardableResult
    public static func delete(account: String) -> Bool { Items(service: service).delete(account) }

    /// The account names saved under this app's service (never the values).
    public static func accounts() -> [String] { Items(service: service).accounts() }

    /// The keys for `accounts` that are saved, as env var name -> value.
    public static func keys(for accounts: [String], read: (String) -> String? = KeychainStore.read) -> [String: String] {
        var out: [String: String] = [:]
        for a in accounts { if let v = read(a), !v.isEmpty { out[a] = v } }
        return out
    }

    /// What the item's generic attribute holds: the names saved, and that older one-per-key items were moved in.
    struct Index: Codable, Equatable {
        var keys: [String]
        var migrated: Bool
    }

    /// The keys, read once per launch and service: every read of the item can ask for the password.
    final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var keys: [String: [String: String]] = [:]
    }
    static let cache = Cache()

    /// The keys of one Keychain service.
    struct Items {
        let service: String

        func save(_ value: String, account: String) -> Bool {
            cache.lock.withLock {
                var keys = load()
                keys[account] = value
                guard write(keys) else { return false }
                deleteLegacy(account)
                return true
            }
        }

        func read(_ account: String) -> String? { cache.lock.withLock { load()[account] } }

        func has(_ account: String) -> Bool {
            let index = readIndex()
            if index?.keys.contains(account) == true { return true }
            return index?.migrated != true && legacyAccounts().contains(account)
        }

        func delete(_ account: String) -> Bool {
            cache.lock.withLock {
                var keys = load()
                let had = keys.removeValue(forKey: account) != nil
                let written = had ? write(keys) : true
                let legacy = deleteLegacy(account)
                return (had && written) || legacy
            }
        }

        func accounts() -> [String] {
            let index = readIndex()
            var names = Set(index?.keys ?? [])
            if index?.migrated != true { names.formUnion(legacyAccounts()) }
            return names.sorted()
        }

        /// Removes the item and every older one (tests).
        func removeAll() {
            cache.lock.withLock {
                for account in legacyAccounts() + [bundleAccount] { deleteLegacy(account) }
                cache.keys[service] = nil
            }
        }

        // Under cache.lock.

        /// All keys: the one item, plus (once) any older one-per-key item, moved into it.
        func load() -> [String: String] {
            if let known = cache.keys[service] { return known }
            var keys: [String: String] = [:]
            if let data = copy(bundleAccount, data: true) as? Data,
               let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
                keys = decoded
            }
            if readIndex()?.migrated != true {
                let legacy = legacyAccounts().filter { keys[$0] == nil }
                for account in legacy {
                    if let data = copy(account, data: true) as? Data, let v = String(data: data, encoding: .utf8) { keys[account] = v }
                }
                // Moved in; the old items go (best effort: the index says they were moved, so they are never read again).
                if write(keys) { legacy.forEach { deleteLegacy($0) } }
            }
            cache.keys[service] = keys
            return keys
        }

        func write(_ keys: [String: String]) -> Bool {
            guard let data = try? JSONEncoder().encode(keys),
                  let index = try? JSONEncoder().encode(Index(keys: keys.keys.sorted(), migrated: true)) else { return false }
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: service, kSecAttrAccount as String: bundleAccount]
            let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: index,
                                             kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked]
            let saved = KeychainWrite.save(
                update: { SecItemUpdate(query as CFDictionary, attributes as CFDictionary) },
                insert: { SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) }
            )
            if saved { cache.keys[service] = keys }
            return saved
        }

        func readIndex() -> Index? {
            guard let attrs = copy(bundleAccount, data: false) as? [String: Any],
                  let data = attrs[kSecAttrGeneric as String] as? Data else { return nil }
            return try? JSONDecoder().decode(Index.self, from: data)
        }

        /// One item: its data (may ask for the password) or its attributes (never asks).
        func copy(_ account: String, data: Bool) -> CFTypeRef? {
            var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecMatchLimit as String: kSecMatchLimitOne]
            q[data ? kSecReturnData as String : kSecReturnAttributes as String] = true
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
            return out
        }

        /// Older builds' one-per-key items (names only).
        func legacyAccounts() -> [String] {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
            return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0 != bundleAccount }
        }

        @discardableResult
        func deleteLegacy(_ account: String) -> Bool {
            let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
            return SecItemDelete(q as CFDictionary) == errSecSuccess
        }
    }
}
