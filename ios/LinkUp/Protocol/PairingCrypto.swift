import CryptoKit
import Foundation
import Security

// MARK: - Pairing & LOC Crypto Errors (§7.3, §7.4)

public enum PairingCryptoError: Error, Equatable, Sendable {
    case invalidKeyLength
    case weakSharedSecret
    case invalidLocPayloadLength
    case aeadDecryptionFailed
    case invalidPlaintext
    case invalidSignature
    case keychainError(OSStatus)
}

// MARK: - LOC Plaintext (§5.3, §7.3)

public struct LocPlaintext: Equatable, Hashable, Sendable {
    public static let flagStop: UInt8 = 0x01
    /// SPEC v1.3.1 (RADAR-3): "my radar is open, please answer for 30 s".
    public static let flagReq: UInt8 = 0x02
    /// SPEC v1.3.1 (RADAR-3): no position in this frame (coordinates and accuracy MUST be 0).
    public static let flagNoFix: UInt8 = 0x04
    public static let knownFlagsMask: UInt8 = 0x07

    public let latE7: Int32
    public let lonE7: Int32
    public let accuracyDm: UInt16
    public let seq: UInt32
    public let locFlags: UInt8
    public let reserved: UInt8

    public var isStop: Bool {
        (locFlags & Self.flagStop) != 0
    }

    public var isRequest: Bool {
        (locFlags & Self.flagReq) != 0
    }

    public var hasPosition: Bool {
        (locFlags & (Self.flagStop | Self.flagNoFix)) == 0
    }

    /// SPEC v1.3.1 §5.3 `loc_flags` rules, checked after AEAD and before the seq replay window advances.
    /// Error strings match `core/radar/radar.mjs` `decodePlaintext` (`radar3_vectors.json` `plaintext_errors`).
    public var validationError: String? {
        if (locFlags & ~Self.knownFlagsMask) != 0 { return "unknown_flag" }
        if seq < 1 { return "seq_range" }
        let stop = (locFlags & Self.flagStop) != 0
        let noFix = (locFlags & Self.flagNoFix) != 0
        if stop && locFlags != Self.flagStop { return "stop_not_alone" }
        if stop || noFix {
            if latE7 != 0 || lonE7 != 0 || accuracyDm != 0 { return "coords_with_stop_or_nofix" }
            return nil
        }
        if latE7 < -900_000_000 || latE7 > 900_000_000 { return "lat_range" }
        if lonE7 < -1_800_000_000 || lonE7 > 1_800_000_000 { return "lon_range" }
        if accuracyDm == 0 { return "accuracy_zero" }
        return nil
    }

    public init(
        latE7: Int32,
        lonE7: Int32,
        accuracyDm: UInt16,
        seq: UInt32,
        locFlags: UInt8 = 0,
        reserved: UInt8 = 0
    ) {
        self.latE7 = latE7
        self.lonE7 = lonE7
        self.accuracyDm = accuracyDm
        self.seq = seq
        self.locFlags = locFlags
        self.reserved = reserved
    }

    /// Encodes the 16-byte big-endian `LOC` plaintext (§5.3).
    public func encode() -> Data {
        var out = Data()
        out.reserveCapacity(16)
        let latBits = UInt32(bitPattern: latE7)
        let lonBits = UInt32(bitPattern: lonE7)
        out.append(UInt8((latBits >> 24) & 0xFF))
        out.append(UInt8((latBits >> 16) & 0xFF))
        out.append(UInt8((latBits >> 8) & 0xFF))
        out.append(UInt8(latBits & 0xFF))
        out.append(UInt8((lonBits >> 24) & 0xFF))
        out.append(UInt8((lonBits >> 16) & 0xFF))
        out.append(UInt8((lonBits >> 8) & 0xFF))
        out.append(UInt8(lonBits & 0xFF))
        out.append(UInt8((accuracyDm >> 8) & 0xFF))
        out.append(UInt8(accuracyDm & 0xFF))
        out.append(UInt8((seq >> 24) & 0xFF))
        out.append(UInt8((seq >> 16) & 0xFF))
        out.append(UInt8((seq >> 8) & 0xFF))
        out.append(UInt8(seq & 0xFF))
        out.append(locFlags)
        out.append(reserved)
        return out
    }

    /// Decodes a 16-byte big-endian `LOC` plaintext (§5.3).
    public static func decode(_ data: Data) throws -> LocPlaintext {
        guard data.count == 16 else {
            throw PairingCryptoError.invalidPlaintext
        }
        let b = [UInt8](data)
        let latBits = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        let lonBits = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7])
        let accuracyDm = (UInt16(b[8]) << 8) | UInt16(b[9])
        let seq = (UInt32(b[10]) << 24) | (UInt32(b[11]) << 16) | (UInt32(b[12]) << 8) | UInt32(b[13])
        let locFlags = b[14]
        let reserved = b[15]
        // v1.3.1: flag rules are checked by `validationError` after decryption (RADAR-3), not here.
        return LocPlaintext(
            latE7: Int32(bitPattern: latBits),
            lonE7: Int32(bitPattern: lonBits),
            accuracyDm: accuracyDm,
            seq: seq,
            locFlags: locFlags,
            reserved: reserved
        )
    }
}

// MARK: - Persistent Device Key Store (§7.3)

/// Manages the device's persistent Ed25519 identity keypair (`ik`) and X25519 location keypair (`pk`),
/// stored in iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) with an in-memory
/// initializer for unit tests.
public final class DeviceKeyStore: @unchecked Sendable {
    public static let keychainService = "org.linkup.device.keys.v1"
    private static let ed25519Account = "ed25519_ik_private"
    private static let x25519Account = "x25519_pk_private"

    public let ed25519PrivateKey: Curve25519.Signing.PrivateKey
    public let x25519PrivateKey: Curve25519.KeyAgreement.PrivateKey

    /// 32-byte raw Ed25519 identity public key (`ik`).
    public var ed25519PublicKeyData: Data {
        ed25519PrivateKey.publicKey.rawRepresentation
    }

    /// 32-byte raw X25519 location public key (`pk`).
    public var x25519PublicKeyData: Data {
        x25519PrivateKey.publicKey.rawRepresentation
    }

    /// 8-hex-character fingerprint of `ed25519PublicKeyData` (`SHA-256(ik)[0..<4]`).
    public var ed25519FingerprintHex: String {
        PairingCrypto.ed25519FingerprintHex(ed25519PublicKeyData)
    }

    /// In-memory initializer for unit tests and deterministic fixtures.
    public init(
        ed25519PrivateKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey(),
        x25519PrivateKey: Curve25519.KeyAgreement.PrivateKey = Curve25519.KeyAgreement.PrivateKey()
    ) {
        self.ed25519PrivateKey = ed25519PrivateKey
        self.x25519PrivateKey = x25519PrivateKey
    }

    /// Initializes from raw 32-byte private key representations (in-memory).
    public convenience init(ed25519SeedData: Data, x25519PrivateData: Data) throws {
        guard ed25519SeedData.count == 32, x25519PrivateData.count == 32 else {
            throw PairingCryptoError.invalidKeyLength
        }
        let ik = try Curve25519.Signing.PrivateKey(rawRepresentation: ed25519SeedData)
        let xk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x25519PrivateData)
        self.init(ed25519PrivateKey: ik, x25519PrivateKey: xk)
    }

    /// Loads existing Ed25519 + X25519 keypairs from iOS Keychain, or generates and persists new ones.
    public static func loadOrCreateFromKeychain(
        service: String = keychainService
    ) -> DeviceKeyStore {
        let edKey: Curve25519.Signing.PrivateKey
        if let rawEd = readKeychainData(service: service, account: ed25519Account),
           let loaded = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawEd) {
            edKey = loaded
        } else {
            let created = Curve25519.Signing.PrivateKey()
            let status = writeKeychainData(created.rawRepresentation, service: service, account: ed25519Account)
            if status != errSecSuccess {
                NSLog("[LinkUp][Keychain] Failed to persist Ed25519 identity key (status=%d); keeping in memory for this session.", Int(status))
            }
            edKey = created
        }

        let xKey: Curve25519.KeyAgreement.PrivateKey
        if let rawX = readKeychainData(service: service, account: x25519Account),
           let loaded = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawX) {
            xKey = loaded
        } else {
            let created = Curve25519.KeyAgreement.PrivateKey()
            let status = writeKeychainData(created.rawRepresentation, service: service, account: x25519Account)
            if status != errSecSuccess {
                NSLog("[LinkUp][Keychain] Failed to persist X25519 location key (status=%d); keeping in memory for this session.", Int(status))
            }
            xKey = created
        }

        return DeviceKeyStore(ed25519PrivateKey: edKey, x25519PrivateKey: xKey)
    }

    /// Signs arbitrary bytes using the device's Ed25519 identity private key (`ik`).
    public func sign(_ data: Data) throws -> Data {
        try ed25519PrivateKey.signature(for: data)
    }

    // MARK: - Keychain Helpers

    static func readKeychainData(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    @discardableResult
    static func writeKeychainData(_ data: Data, service: String, account: String) -> OSStatus {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        return SecItemAdd(addQuery as CFDictionary, nil)
    }
}

// MARK: - Pure Deterministic v1.3 Crypto Functions (§7.3, §7.4)

public enum PairingCrypto {
    /// 8 lowercase hex characters = `SHA-256(ik)[0..<4]` (§7.4).
    public static func ed25519FingerprintHex(_ publicKey: Data) -> String {
        Data(SHA256.hash(data: publicKey).prefix(4)).hexString
    }

    /// Raw 32-byte SHA-256 digest.
    public static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// Constant-time equality comparison for MACs and proofs.
    public static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    /// Verifies a frame's trailing 64-byte Ed25519 signature against `publicKeyData` (32 B).
    public static func verifyEd25519Signature(frame: LinkUpFrame, publicKeyData: Data) -> Bool {
        guard let sig = frame.signature,
              sig.count == BLEConstants.signatureSize,
              publicKeyData.count == BLEConstants.publicKeySize else {
            return false
        }
        do {
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
            return publicKey.isValidSignature(sig, for: frame.signedBytes())
        } catch {
            return false
        }
    }

    // MARK: - Mandatory QR-Bound Proofs (§7.4)

    /// `HMAC-SHA256(key = t, msg = "linkup-freq-v1" || src_id || sender_ik || sender_xpk || msg_id)[0..<16]`
    public static func computeFriendReqProof(
        token: Data,
        srcId: Data,
        senderIk: Data,
        senderXpk: Data,
        msgId: Data
    ) -> Data {
        var msg = Data("linkup-freq-v1".utf8)
        msg.append(srcId)
        msg.append(senderIk)
        msg.append(senderXpk)
        msg.append(msgId)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: token))
        return Data(mac.prefix(16))
    }

    /// `HMAC-SHA256(key = t, msg = "linkup-fack-v1" || src_id || dst_id || req_msg_id || nonce_B || ack_msg_id)[0..<16]`
    public static func computeFriendAckProof(
        token: Data,
        srcId: Data,
        dstId: Data,
        reqMsgId: Data,
        nonceB: Data,
        ackMsgId: Data
    ) -> Data {
        var msg = Data("linkup-fack-v1".utf8)
        msg.append(srcId)
        msg.append(dstId)
        msg.append(reqMsgId)
        msg.append(nonceB)
        msg.append(ackMsgId)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: token))
        return Data(mac.prefix(16))
    }

    /// `HMAC-SHA256(key = t, msg = "linkup-fconf-v1" || src_id || dst_id || req_msg_id || nonce_B || confirm_msg_id)[0..<16]`
    public static func computeFriendConfirmProof(
        token: Data,
        srcId: Data,
        dstId: Data,
        reqMsgId: Data,
        nonceB: Data,
        confirmMsgId: Data
    ) -> Data {
        var msg = Data("linkup-fconf-v1".utf8)
        msg.append(srcId)
        msg.append(dstId)
        msg.append(reqMsgId)
        msg.append(nonceB)
        msg.append(confirmMsgId)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: token))
        return Data(mac.prefix(16))
    }

    // MARK: - 6-Digit Short Authentication String (§7.4)

    /// Derives the 6-digit zero-padded Short Authentication String (SAS):
    /// `HKDF-SHA256(ikm = t || ikA || ikB || xpkA || xpkB || nonceB, salt = min_lex(idA, idB) || max_lex(idA, idB), info = "linkup-sas-v1", L = 4)`
    public static func deriveSAS(
        token: Data,
        idA: Data,
        idB: Data,
        ikA: Data,
        ikB: Data,
        xpkA: Data,
        xpkB: Data,
        nonceB: Data
    ) -> String {
        var ikm = Data()
        ikm.reserveCapacity(token.count + ikA.count + ikB.count + xpkA.count + xpkB.count + nonceB.count)
        ikm.append(token)
        ikm.append(ikA)
        ikm.append(ikB)
        ikm.append(xpkA)
        ikm.append(xpkB)
        ikm.append(nonceB)

        let salt = orderedPairSalt(idA, idB)
        let info = Data("linkup-sas-v1".utf8)

        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: 4
        )
        let bytes = derived.withUnsafeBytes { [UInt8]($0) }
        let value = (UInt32(bytes[0]) << 24)
            | (UInt32(bytes[1]) << 16)
            | (UInt32(bytes[2]) << 8)
            | UInt32(bytes[3])
        let code = value % 1_000_000
        return String(format: "%06u", code)
    }

    // MARK: - Pairwise Directional LOC Key Derivation & AEAD (§7.3)

    /// Derives directional `LOC` AES-256-GCM key and 8-byte key fingerprint (`SHA-256(K)[0..<8]`).
    public static func deriveLocKey(
        myPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey,
        srcId: Data,
        dstId: Data
    ) throws -> (key: SymmetricKey, keyFingerprint: Data) {
        let shared = try myPrivateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
        let isAllZero = shared.withUnsafeBytes { bytes in
            bytes.allSatisfy { $0 == 0 }
        }
        guard !isAllZero else {
            throw PairingCryptoError.weakSharedSecret
        }

        let salt = orderedPairSalt(srcId, dstId)
        var info = Data("linkup-loc-v1".utf8)
        info.append(srcId)
        info.append(dstId)

        let key = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: info,
            outputByteCount: 32
        )
        let keyBytes = key.withUnsafeBytes { Data($0) }
        let fingerprint = Data(SHA256.hash(data: keyBytes).prefix(8))
        return (key: key, keyFingerprint: fingerprint)
    }

    /// Encrypts a 16-byte `LocPlaintext` with AES-256-GCM using `headerBytes` (38 B) as AAD.
    /// Returns the 44-byte wire payload: `nonce (12 B) || ciphertext (16 B) || tag (16 B)`.
    public static func encryptLocPayload(
        plaintext: LocPlaintext,
        headerBytes: Data,
        key: SymmetricKey,
        nonce: Data? = nil
    ) throws -> Data {
        let gcmNonce: AES.GCM.Nonce
        if let nonce {
            guard nonce.count == 12 else {
                throw PairingCryptoError.invalidLocPayloadLength
            }
            gcmNonce = try AES.GCM.Nonce(data: nonce)
        } else {
            gcmNonce = AES.GCM.Nonce()
        }

        let sealed = try AES.GCM.seal(
            plaintext.encode(),
            using: key,
            nonce: gcmNonce,
            authenticating: headerBytes
        )
        var out = Data()
        out.reserveCapacity(44)
        out.append(contentsOf: gcmNonce)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Decrypts and authenticates a `LOC` (`0x04`) frame using the 38-byte wire header as AAD (§7.3).
    public static func decryptLocPayload(
        frame: LinkUpFrame,
        myPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey
    ) throws -> LocPlaintext {
        guard frame.type == .loc, frame.payload.count == 44 else {
            throw PairingCryptoError.invalidLocPayloadLength
        }
        let (key, _) = try deriveLocKey(
            myPrivateKey: myPrivateKey,
            peerPublicKey: peerPublicKey,
            srcId: frame.srcId,
            dstId: frame.dstId
        )

        let bytes = [UInt8](frame.payload)
        let nonceData = Data(bytes[0..<12])
        let ciphertext = Data(bytes[12..<28])
        let tag = Data(bytes[28..<44])

        do {
            let gcmNonce = try AES.GCM.Nonce(data: nonceData)
            let sealedBox = try AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: ciphertext, tag: tag)
            let plaintextBytes = try AES.GCM.open(
                sealedBox,
                using: key,
                authenticating: frame.headerBytes
            )
            return try LocPlaintext.decode(plaintextBytes)
        } catch let error as PairingCryptoError {
            throw error
        } catch {
            throw PairingCryptoError.aeadDecryptionFailed
        }
    }

    /// Returns `min_lex(a, b) || max_lex(a, b)` (16 bytes for two 8-byte user IDs).
    public static func orderedPairSalt(_ a: Data, _ b: Data) -> Data {
        var salt = Data()
        salt.reserveCapacity(a.count + b.count)
        if a.lexicographicallyPrecedes(b) {
            salt.append(a)
            salt.append(b)
        } else {
            salt.append(b)
            salt.append(a)
        }
        return salt
    }
}
