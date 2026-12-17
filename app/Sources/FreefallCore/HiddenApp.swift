import Foundation

/// An app the user keeps out of every screenshot (Settings > Privacy). Its
/// windows are left out of the picture, and while it is in front no picture,
/// no focused text and no app name goes out at all.
public struct HiddenApp: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String  // bundle identifier
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Hidden until the user shows them: what they display is secret by nature.
    public static let defaults = [
        HiddenApp(id: "com.apple.Passwords", name: "Passwords"),
        HiddenApp(id: "com.apple.keychainaccess", name: "Keychain Access"),
        HiddenApp(id: "com.1password.1password", name: "1Password"),
        HiddenApp(id: "com.bitwarden.desktop", name: "Bitwarden"),
    ]

    static let key = "hiddenApps"

    public static func load(from d: UserDefaults) -> [HiddenApp] {
        guard let data = d.data(forKey: key), let list = try? JSONDecoder().decode([HiddenApp].self, from: data) else { return defaults }
        return list
    }

    public static func save(_ list: [HiddenApp], to d: UserDefaults) {
        if let data = try? JSONEncoder().encode(list) { d.set(data, forKey: key) }
    }

    public static func hides(_ bundleID: String?, in hidden: Set<String>) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        // Helpers too: com.1password.1password.helper belongs to 1Password.
        return hidden.contains { id == $0.lowercased() || id.hasPrefix($0.lowercased() + ".") }
    }
}
