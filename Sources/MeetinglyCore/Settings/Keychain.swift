import Foundation
import Security

/// LLM API keys live in the macOS Keychain, never in a plain-text config file (FR-31, NFR-4).
public protocol SecretStore: AnyObject {
    func secret(for account: String) -> String?
    func setSecret(_ secret: String?, for account: String)
}

public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    public static let shared = KeychainSecretStore()
    private let service: String

    public init(service: String = "com.meetingly.app") {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func secret(for account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
            let data = item as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setSecret(_ secret: String?, for account: String) {
        let q = query(account)
        SecItemDelete(q as CFDictionary)
        guard let secret, !secret.isEmpty, let data = secret.data(using: .utf8) else { return }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var storage: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func secret(for account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[account]
    }
    public func setSecret(_ secret: String?, for account: String) {
        lock.lock(); defer { lock.unlock() }
        if let secret, !secret.isEmpty { storage[account] = secret } else { storage.removeValue(forKey: account) }
    }
}

public enum SecretAccounts {
    public static let summarizationAPIKey = "summarization.apiKey"
}
