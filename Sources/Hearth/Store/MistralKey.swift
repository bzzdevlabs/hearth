import Foundation
import Security

/// The Mistral API key. Kept in the login Keychain (a generic password whose service is the app's bundle identifier
/// and whose account is "mistral"), never in settings.json and never logged. For scripted tests only, the
/// environment variable MISTRAL_API_KEY takes precedence and is never stored.
///
/// The app is signed ad hoc, so the Keychain ties the item to one build: after a new build macOS may ask once more
/// whether Hearth may read it. The key is read at most once per launch and then kept in memory.
enum MistralKey {
    static let account = "mistral"
    static var service: String { Bundle.main.bundleIdentifier ?? "local.hearth.app" }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: String?
    nonisolated(unsafe) private static var didRead = false

    /// The key set by the environment (tests only).
    static var fromEnvironment: String? {
        let v = ProcessInfo.processInfo.environment["MISTRAL_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return v.isEmpty ? nil : v
    }

    /// Whether a key is available, without reading the secret itself (reading attributes asks for no permission).
    static var isSet: Bool {
        if fromEnvironment != nil { return true }
        lock.lock(); defer { lock.unlock() }
        if didRead { return cached != nil }
        return storedItemExists()
    }

    /// The key, from the environment or the Keychain. Nil when there is none.
    static func current() -> String? {
        if let env = fromEnvironment { return env }
        lock.lock(); defer { lock.unlock() }
        if !didRead {
            cached = readStored()
            didRead = true
        }
        return cached
    }

    /// Stores a key in the Keychain, replacing any earlier one. Returns an error text, or nil on success.
    @discardableResult
    static func save(_ key: String) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "The key is empty." }
        let query = baseQuery()
        let attributes: [String: Any] = [kSecValueData as String: Data(trimmed.utf8),
                                         kSecAttrLabel as String: "Hearth — Mistral API key"]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            for (k, v) in attributes { add[k] = v }
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return "The Keychain refused to store the key (\(message(status)))." }
        lock.lock()
        cached = trimmed
        didRead = true
        lock.unlock()
        return nil
    }

    /// Removes the key from the Keychain. Returns an error text, or nil on success.
    @discardableResult
    static func remove() -> String? {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        lock.lock()
        cached = nil
        didRead = true
        lock.unlock()
        guard status == errSecSuccess || status == errSecItemNotFound else {
            return "The Keychain refused to remove the key (\(message(status)))."
        }
        return nil
    }

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func storedItemExists() -> Bool {
        var q = baseQuery()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    private static func readStored() -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}
