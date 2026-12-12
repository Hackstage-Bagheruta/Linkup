import CryptoKit
import Foundation
import Security

// LOW-6 §5 (1837bea6): one anonymous Ed25519 key pair per install, used only to sign REPORT / VOTE.
// Separate from user_id, the identity key and the location key; never shown, never linked to a name.

public protocol AnonymousReportKeyStoring: AnyObject {
    /// The install's anonymous signing key (created on first use).
    func loadOrCreate() -> Curve25519.Signing.PrivateKey
}

/// Stored in the Keychain, this device only (not in backups, not synced).
public final class KeychainAnonymousReportKeyStore: AnonymousReportKeyStoring {
    private let service: String
    private let account: String
    private var cached: Curve25519.Signing.PrivateKey?

    public init(service: String = "org.linkup.app.low6.anonymous-report-key", account: String = "v1") {
        self.service = service
        self.account = account
    }

    public func loadOrCreate() -> Curve25519.Signing.PrivateKey {
        if let cached { return cached }
        if let stored = read(), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: stored) {
            cached = key
            return key
        }
        let key = Curve25519.Signing.PrivateKey()
        // If the Keychain write fails, the key still works for this run and a new one is made next launch.
        write(key.rawRepresentation)
        cached = key
        return key
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func read() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { return nil }
        return data
    }

    private func write(_ data: Data) {
        SecItemDelete(baseQuery as CFDictionary)
        var attributes = baseQuery
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }
}

/// Tests and previews: a fixed key (from a 32-byte seed) or a fresh random one.
public final class InMemoryAnonymousReportKeyStore: AnonymousReportKeyStoring {
    private let key: Curve25519.Signing.PrivateKey

    public init(seed: Data? = nil) {
        if let seed, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) {
            self.key = key
        } else {
            self.key = Curve25519.Signing.PrivateKey()
        }
    }

    public func loadOrCreate() -> Curve25519.Signing.PrivateKey { key }
}
