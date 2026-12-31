import Foundation
import Security

enum TokenStore {
    private static let service = "dev.bgenc.mersu.meter"

    /// Dev builds are ad-hoc signed, so their code identity changes with every
    /// build and macOS asks for Keychain access again on every read. They load
    /// every stored key once at startup and answer from memory after that.
    /// Release builds carry a Developer ID and keep reading only the key a
    /// provider asks for.
    private static let keepsTokensInMemory = isAdHocSigned

    private static let isAdHocSigned: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let information = information as? [String: Any],
              let flags = information[kSecCodeInfoFlags as String] as? UInt32 else { return false }
        return SecCodeSignatureFlags(rawValue: flags).contains(.adhoc)
    }()

    private static let memoryLock = NSLock()
    private static var memory: [String: String]?

    /// Starts the one-time Keychain read on a background queue. Only dev builds
    /// do anything here; call it during app startup.
    static func prefetch() {
        guard keepsTokensInMemory else { return }
        DispatchQueue.global(qos: .utility).async { _ = cachedTokens() }
    }

    private static func cachedTokens() -> [String: String] {
        memoryLock.lock()
        defer { memoryLock.unlock() }
        if let memory { return memory }
        let loaded = readAllFromKeychain()
        memory = loaded
        return loaded
    }

    private static func readAllFromKeychain() -> [String: String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess else {
            Log.error("keychain: listing keys failed, \(KeychainError(status: status).localizedDescription)")
            return [:]
        }
        var tokens: [String: String] = [:]
        for item in result as? [[String: Any]] ?? [] {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            if let token = readFromKeychain(account) {
                tokens[account] = token
            }
        }
        return tokens
    }

    static func token(for account: String) -> String? {
        if keepsTokensInMemory { return cachedTokens()[account] }
        return readFromKeychain(account)
    }

    private static func readFromKeychain(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            if status != errSecItemNotFound {
                Log.error("keychain: reading \(account) failed, \(KeychainError(status: status).localizedDescription)")
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ token: String, for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
        ]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecItemNotFound {
            var item = query
            item.merge(attributes) { $1 }
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw KeychainError(status: status) }
        } else if update != errSecSuccess {
            throw KeychainError(status: update)
        }
        if keepsTokensInMemory {
            memoryLock.lock()
            if memory != nil { memory?[account] = token }
            memoryLock.unlock()
        }
        Log.info("keychain: stored a key for \(account)")
    }

    static func remove(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            if keepsTokensInMemory {
                memoryLock.lock()
                if memory != nil { memory?.removeValue(forKey: account) }
                memoryLock.unlock()
            }
            Log.info("keychain: removed the key for \(account)")
        } else {
            Log.error("keychain: removing \(account) failed, \(KeychainError(status: status).localizedDescription)")
        }
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
        return "Keychain: \(message)"
    }
}
