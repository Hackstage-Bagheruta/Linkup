import CryptoKit
import Foundation

// MARK: - OrganizerKey (§7.2)

public enum OrganizerKeyError: Error, Equatable, Sendable {
    case invalidPublicKeyLength(Int)
    case invalidPublicKeyHex(String)
    case storeFull(maxKeys: Int)
    case invalidQRPayload
    case bundledResourceNotFound(String)
}

public struct OrganizerKey: Codable, Equatable, Hashable, Sendable {
    public let keyId: UInt8
    public let publicKey: Data
    public let label: String

    /// Expected `src_id` for broadcasts signed by this key: first 8 bytes of `SHA-256(publicKey)` (§2, §7.1).
    public var expectedSourceId: Data {
        Data(SHA256.hash(data: publicKey).prefix(BLEConstants.userIdLength))
    }

    public init(keyId: UInt8, publicKey: Data, label: String) throws {
        guard publicKey.count == BLEConstants.publicKeySize else {
            throw OrganizerKeyError.invalidPublicKeyLength(publicKey.count)
        }
        self.keyId = keyId
        self.publicKey = publicKey
        self.label = label
    }

    public init(keyId: UInt8, publicKeyHex: String, label: String) throws {
        guard publicKeyHex.count == BLEConstants.publicKeySize * 2,
              let data = Data(hexString: publicKeyHex) else {
            throw OrganizerKeyError.invalidPublicKeyHex(publicKeyHex)
        }
        try self.init(keyId: keyId, publicKey: data, label: label)
    }

    private enum CodingKeys: String, CodingKey {
        case keyId = "key_id"
        case pk
        case label
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let keyId = try container.decode(UInt8.self, forKey: .keyId)
        let pkHex = try container.decode(String.self, forKey: .pk)
        let label = try container.decode(String.self, forKey: .label)
        try self.init(keyId: keyId, publicKeyHex: pkHex, label: label)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyId, forKey: .keyId)
        try container.encode(publicKey.hexString, forKey: .pk)
        try container.encode(label, forKey: .label)
    }
}

// MARK: - Verification Result (§7.1)

public enum BroadcastVerificationResult: Equatable, Sendable {
    case valid(OrganizerKey)
    case unknownKey(UInt8)
    case organizerSourceMismatch
    case badSignature
    case notBroadcast
}

// MARK: - OrganizerKeyStore (§7)

/// Stores up to 8 preloaded or QR-scanned organizer Ed25519 public keys and verifies `BCAST` frames.
public final class OrganizerKeyStore {
    private var keysById: [UInt8: OrganizerKey] = [:]

    public init(keys: [OrganizerKey] = []) throws {
        for key in keys {
            try addKey(key)
        }
    }

    public var allKeys: [OrganizerKey] {
        keysById.values.sorted { $0.keyId < $1.keyId }
    }

    public func key(for keyId: UInt8) -> OrganizerKey? {
        keysById[keyId]
    }

    public func label(for keyId: UInt8) -> String? {
        keysById[keyId]?.label
    }

    /// Loads bundled `org_keys.json` (falling back to an empty store if absent).
    /// The RFC 8032 demo organizer key exists only in this debug path (AUDIT-1); release builds
    /// ship an empty store and no demo seed/public key.
    public static func loadBundled(
        bundle: Bundle = .main,
        resourceName: String = "org_keys"
    ) -> OrganizerKeyStore {
        let store = (try? OrganizerKeyStore()) ?? { fatalError("Empty key store cannot fail") }()
        try? store.loadBundledJSON(bundle: bundle, resourceName: resourceName)
#if DEBUG
        if store.key(for: 1) == nil,
           let demoPk = Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex) {
            try? store.addKey(keyId: 1, publicKey: demoPk, label: "Demo Organizer Test Key 1 (debug only)")
        }
        // ANNOUNCE-KEY: debug-only trust anchors generated from fixtures/org/desk_key.debug.json
        // (tools/org/debug_trust_anchor.mjs). Empty unless the developer named a real desk key with
        // key_id 2..8; a release build compiles both this loop and the constant away, so no shipped
        // app trusts an organizer it did not receive through the confirmation flow.
        for anchor in DeskTrustAnchorDebug.keys {
            guard store.key(for: anchor.keyId) == nil,
                  let pk = Data(hexString: anchor.publicKeyHex) else { continue }
            try? store.addKey(keyId: anchor.keyId, publicKey: pk, label: anchor.label)
        }
#endif
        return store
    }

    /// Adds or replaces an organizer key. Enforces the §7.2 cap of 8 keys.
    public func addKey(_ key: OrganizerKey) throws {
        if keysById[key.keyId] == nil && keysById.count >= BLEConstants.maxOrganizerKeys {
            throw OrganizerKeyError.storeFull(maxKeys: BLEConstants.maxOrganizerKeys)
        }
        keysById[key.keyId] = key
    }

    /// Convenience overload accepting raw key components.
    public func addKey(keyId: UInt8, publicKey: Data, label: String) throws {
        let key = try OrganizerKey(keyId: keyId, publicKey: publicKey, label: label)
        try addKey(key)
    }

    /// Loads organizer keys from `org_keys.json` data (`[{"key_id":1,"pk":"...","label":"..."}]`).
    public func loadJSON(_ data: Data) throws {
        let decoded = try JSONDecoder().decode([OrganizerKey].self, from: data)
        for key in decoded {
            try addKey(key)
        }
    }

    /// Loads organizer keys from a bundled JSON resource (defaults to `org_keys.json` in `Bundle.main`).
    public func loadBundledJSON(
        bundle: Bundle = .main,
        resourceName: String = "org_keys"
    ) throws {
        guard let url = bundle.url(forResource: resourceName, withExtension: "json") else {
            throw OrganizerKeyError.bundledResourceNotFound("\(resourceName).json")
        }
        let data = try Data(contentsOf: url)
        try loadJSON(data)
    }

    /// Adds an organizer key from a scanned `linkup://org?v=1&kid=...&pk=...&l=...` QR URI (§8.2).
    @discardableResult
    public func addFromQR(_ uri: String) throws -> OrganizerKey {
        let payload = try QRPayload.decodeURI(uri)
        guard case let .organizer(keyId, publicKey, label) = payload else {
            throw OrganizerKeyError.invalidQRPayload
        }
        let key = try OrganizerKey(keyId: keyId, publicKey: publicKey, label: label)
        try addKey(key)
        return key
    }

    /// Verifies a `BCAST` frame's `key_id`, `src_id == SHA256(pk)[0..<8]`, and Ed25519 signature (§7.1).
    public func verify(frame: LinkUpFrame) -> BroadcastVerificationResult {
        guard frame.type == .bcast,
              let bcast = frame.broadcastPayload,
              let signature = frame.signature,
              signature.count == BLEConstants.signatureSize else {
            return .notBroadcast
        }

        guard let orgKey = keysById[bcast.keyId] else {
            return .unknownKey(bcast.keyId)
        }

        guard frame.srcId == orgKey.expectedSourceId else {
            return .organizerSourceMismatch
        }

        do {
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: orgKey.publicKey)
            let isValid = publicKey.isValidSignature(signature, for: frame.signedBytes())
            return isValid ? .valid(orgKey) : .badSignature
        } catch {
            return .badSignature
        }
    }
}
