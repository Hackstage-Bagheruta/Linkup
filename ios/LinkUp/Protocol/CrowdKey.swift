import CryptoKit
import Foundation

// PRIV-KEYLINK (docs/spec/HEAT.md §3.1, reference core/heatmap/crowd_key.mjs): the key that signs the crowd
// uplinks (POST /crowd, and POST /grid if it ever ships) is NOT the LOW-6 AnonymousReportKey. It is derived
// one-way from the report seed, so the server cannot join an install's zone presence to the reports (with
// lat/lon) it authored:
//
//   crowd_seed = HKDF-SHA256(ikm = report seed (32 B), salt = 32 × 0x00, info = "linkup-crowd-key-v1", L = 32)
//   crowd key  = Ed25519 (Curve25519.Signing) key from crowd_seed
//
// No new storage: the crowd key is recomputed from the report key whenever needed. REPORT/VOTE keep the report key.

public enum CrowdKey {
    public static let hkdfInfo = "linkup-crowd-key-v1"
    public static let hkdfSalt = Data(repeating: 0, count: 32)
    public static let seedBytes = 32

    public enum DeriveError: Error, Equatable {
        /// The report seed is not 32 bytes (or, for the hex form, not 64 lowercase hex chars).
        case invalidSeed
    }

    /// 32-byte crowd seed from the 32-byte anonymous report seed.
    public static func crowdSeed(fromReportSeed reportSeed: Data) throws -> Data {
        guard reportSeed.count == seedBytes else { throw DeriveError.invalidSeed }
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: reportSeed),
            salt: hkdfSalt,
            info: Data(hkdfInfo.utf8),
            outputByteCount: seedBytes
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Same as `crowdSeed(fromReportSeed:)` for the vector form: exactly 64 lowercase hex chars.
    public static func crowdSeed(fromReportSeedHex hex: String) throws -> Data {
        guard hex.utf8.count == 2 * seedBytes,
              hex.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            throw DeriveError.invalidSeed
        }
        var bytes = Data(capacity: seedBytes)
        var it = hex.utf8.makeIterator()
        func nibble(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : c - 0x61 + 10 }
        while let hi = it.next(), let lo = it.next() { bytes.append(nibble(hi) << 4 | nibble(lo)) }
        return try crowdSeed(fromReportSeed: bytes)
    }

    /// The crowd signing key for an install whose anonymous report key is `reportKey`.
    public static func signingKey(fromReportKey reportKey: Curve25519.Signing.PrivateKey) -> Curve25519.Signing.PrivateKey {
        // A CryptoKit Ed25519 private key's rawRepresentation is its 32-byte RFC 8032 seed, so both steps are total.
        let seed = try! crowdSeed(fromReportSeed: reportKey.rawRepresentation)
        return try! Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    }
}
