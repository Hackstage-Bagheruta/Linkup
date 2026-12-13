import Foundation

// DEVICE-ENROLL-IOS: the phone half of `POST /device/v1/enroll` (`server/org/server.mjs`,
// docs/ops/ORGANIZER-PLATFORM.md §5.0), read off the shipped route handler and the Android reference client
// (`feat/android-device-api` a2e7ed1, `deviceapi/DeviceApiDto.kt#DeviceEnrollment`).
//
// Why this file exists at all: the announcement feed of §5.3 is behind `authDevice`, so `GET
// /device/v1/announcements` answers `401 unauthorized` until the install's key is in the server's `devices`
// table. A fresh install had no way to get there — nothing under `ios/` ever called `/device/v1/enroll` — so the
// first poll failed forever and no announcement ever arrived.
//
// What the contract actually requires (every line verified against server.mjs):
//   POST /device/v1/enroll, no Authorization header, JSON body
//     install_pubkey  64 lowercase hex = the raw 32-byte Ed25519 INSTALL public key
//     ts              unix seconds, INTEGER, within the server's `enrollSkewSec` = 300 of its clock
//     sig             128 lowercase hex = Ed25519 over the RULED 56-byte preimage
//                         "linkup-org-enroll-v1"(20 ASCII) || ts(u32 BE) || pubkey(32)
//   answers 201 {enrolled: true, install_pubkey, device_token, token_kind: "install_pubkey"}
//
// The bearer the server then accepts is *the install pubkey itself* (§5.0 [RULED]): no opaque secret is minted,
// so nothing expires and there is no credential to leak. "Token storage" therefore stores a fact — "this install
// key is enrolled here" — never a secret.
//
// Which key is the install key on iOS: the LOW-6 §5 anonymous report key (`AnonymousReportKey`,
// `org.linkup.app.low6.anonymous-report-key` in the Keychain). It is the key that signs REPORT/VOTE, and the
// server binds a frame to the install that enrolled (`frame.src_id == SHA-256(install_pubkey)[0..8]`), so
// signing here with anything else would enroll a key that can never post a report. No second key store is
// created by this task.
//
// Foundation only, on purpose: no CryptoKit, no Security, no URLSession. That is what lets the byte layout, the
// request, the response and the state machine be executed by pure XCTest on Linux
// (`tools/ios/device_enroll_pure_tests.sh`), and the signing key arrives as a closure instead of an import.

/// The frozen enrollment constants (§5.0 + `ORG_CONSTANTS` in `server/org/server.mjs`).
public enum DeviceEnrollConstants {
    /// Exactly as the server's route table spells it; the base URL is a directory (`CloudBackend.baseURL`).
    public static let path = "/device/v1/enroll"
    /// [RULED, §5.0] 20 ASCII bytes.
    public static let timedDomain = "linkup-org-enroll-v1"
    /// 20 ASCII + ts(4, u32 BE) + pubkey(32). Mirrors `ORG_CONSTANTS.enrollTimedPreimageBytes`.
    public static let timedPreimageBytes = 56
    public static let installPubkeyBytes = 32
    public static let signatureBytes = 64
    public static let installPubkeyHexLength = 64
    public static let signatureHexLength = 128
    /// `ORG_CONSTANTS.enrollSkewSec`: the server refuses a `ts` further than this from its own clock.
    public static let clockSkewSec: UInt64 = 300
    /// The server rate-limits enrollment to 10 per hour per install key (`rateLimited(…, 10, 3600)`), so one
    /// attempt per minute is far inside that budget while still recovering quickly from a server that lost its row.
    public static let minEnrollIntervalSec: UInt64 = 60
    /// The only `token_kind` that means "the bearer is your own pubkey" (§5.0 [RULED]).
    public static let tokenKindInstallPubkey = "install_pubkey"
}

/// Everything `POST /device/v1/enroll` can answer that is not an enrollment. Each case is a word the server
/// actually sends, so a log line or a test failure names the contract, not a guess.
public enum DeviceEnrollError: Error, Equatable {
    /// No install key (32 raw bytes) to sign with: the bearer IS the pubkey, so there is nothing to enroll.
    case noInstallKey
    /// 400 `invalid_install_pubkey`: the body did not carry 64 lowercase hex chars.
    case invalidInstallPubkey
    /// 400 `ts_out_of_range`: the phone's clock is more than `clockSkewSec` from the server's. Nothing to retry
    /// on — the honest answer is to skip this round, which the interval bound already guarantees.
    case clockSkew
    /// 400 `invalid_signature` (the shape was not 128 lowercase hex) or 401 `bad_signature` (the bytes did not
    /// verify against the preimage). A different key, or a preimage that is not the RULED one.
    case badSignature
    /// 429 `rate_limited`: more than 10 enrollments for this install key inside an hour.
    case rateLimited
    /// 409: not a shape this server mints (its enrollment is idempotent and answers 201 again). A row exists, so
    /// the caller may present the install pubkey — see `DeviceEnrollOutcome.alreadyEnrolled`.
    case conflict
    /// Any other status the contract does not define.
    case server(status: Int, error: String?)
    /// No network, DNS/TLS failure or the request timeout.
    case offline
    /// Not an HTTP response, or a 201 body that does not decode / does not name our own pubkey.
    case badResponse
}

/// What one enrollment attempt produced.
public enum DeviceEnrollOutcome: Equatable, Sendable {
    /// 201 with `token_kind: "install_pubkey"` and our own pubkey as the bearer.
    case enrolled(DeviceEnrollBearer)
    /// 409: somebody already holds this install key. The bearer is still our own pubkey, so the device surface
    /// can be used — recorded with the kind the server did not tell us.
    case alreadyEnrolled(DeviceEnrollBearer)
    /// The client's own `minEnrollIntervalSec` bound suppressed this attempt: no request left the phone. Not a
    /// server answer, so it is not a `refused` case (a refusal would be about our key or our clock).
    case throttled
    case refused(DeviceEnrollError)

    /// True when this install may present its pubkey to the device surface afterwards.
    public var isEnrolled: Bool {
        switch self {
        case .enrolled, .alreadyEnrolled: return true
        case .throttled, .refused: return false
        }
    }

    public var bearer: DeviceEnrollBearer? {
        switch self {
        case .enrolled(let bearer), .alreadyEnrolled(let bearer): return bearer
        case .throttled, .refused: return nil
        }
    }
}

/// The persisted fact: this install key is enrolled with the organizer backend, and the bearer is its own pubkey.
/// Not a secret (§5.0 mints none), so it is safe to keep next to the other `linkup.*` preferences.
public struct DeviceEnrollBearer: Equatable, Sendable {
    /// 64 lowercase hex — the install pubkey the server answered with.
    public let installPubkeyHex: String
    /// `install_pubkey` when the server said so; empty for the defensive 409 path.
    public let tokenKind: String

    public init(installPubkeyHex: String, tokenKind: String) {
        self.installPubkeyHex = installPubkeyHex
        self.tokenKind = tokenKind
    }

    public var isInstallPubkeyBearer: Bool {
        tokenKind == DeviceEnrollConstants.tokenKindInstallPubkey
    }
}

/// Where the enrollment fact lives. `AppState` uses the app's existing `UserDefaults` (the same store every other
/// `linkup.*` preference uses); tests use the in-memory one. The install *key* is not here: it stays in the
/// Keychain behind `AnonymousReportKeyStoring`, which already survives relaunches.
public protocol DeviceEnrollmentStoring: AnyObject {
    func load() -> DeviceEnrollBearer?
    func save(_ bearer: DeviceEnrollBearer)
    func clear()
}

/// `UserDefaults`-backed store. Two plain strings: the pubkey hex ("enrolled here") and the kind the server named.
public final class UserDefaultsDeviceEnrollmentStore: DeviceEnrollmentStoring {
    public static let pubkeyKey = "linkup.deviceEnroll.installPubkeyHex.v1"
    public static let kindKey = "linkup.deviceEnroll.tokenKind.v1"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> DeviceEnrollBearer? {
        guard let hex = defaults.string(forKey: Self.pubkeyKey),
              DeviceEnrollment.isInstallPubkeyHex(hex) else { return nil }
        return DeviceEnrollBearer(
            installPubkeyHex: hex,
            tokenKind: defaults.string(forKey: Self.kindKey) ?? ""
        )
    }

    public func save(_ bearer: DeviceEnrollBearer) {
        defaults.set(bearer.installPubkeyHex, forKey: Self.pubkeyKey)
        defaults.set(bearer.tokenKind, forKey: Self.kindKey)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.pubkeyKey)
        defaults.removeObject(forKey: Self.kindKey)
    }
}

/// Tests and previews.
public final class InMemoryDeviceEnrollmentStore: DeviceEnrollmentStoring {
    private var stored: DeviceEnrollBearer?

    public init(_ initial: DeviceEnrollBearer? = nil) {
        self.stored = initial
    }

    public func load() -> DeviceEnrollBearer? { stored }

    public func save(_ bearer: DeviceEnrollBearer) { stored = bearer }

    public func clear() { stored = nil }
}

/// The consent gate, next to `AnnouncementsSyncSettings` and `HeatmapSyncSettings`. Enrollment is a request to a
/// server that creates a row keyed by this install's anonymous key, so it is the user's switch, not a default the
/// app takes on its own — and it is inert on a build with no organizer host.
public enum DeviceEnrollSettings {
    public static func isEnabled(registerWithOrganizers: Bool, isConfigured: Bool) -> Bool {
        registerWithOrganizers && isConfigured
    }
}

/// The pure half of enrollment: the RULED preimage, the request body bytes, the 201 body and the status mapping.
/// Nothing here touches the network, the Keychain or a clock.
public enum DeviceEnrollment {
    // MARK: - Preimage (§5.0 [RULED])

    /// `"linkup-org-enroll-v1"`(20 ASCII) || `ts`(u32 BE) || `pubkey`(32) = exactly 56 bytes.
    ///
    /// `ts` is masked to u32 the way the server writes it (`buf.writeUInt32BE(ts >>> 0)`), and the *same* masked
    /// value is what `DeviceEnrollRequest` puts on the wire, so the bytes that were signed and the `ts` the
    /// server validates before verifying cannot disagree (a `ts` past 2106 is masked in both places, never in one).
    ///
    /// - Returns: nil when the key is not 32 bytes — the caller has no install key and must not send anything.
    public static func timedSignedBytes(ts: UInt64, installPublicKey: Data) -> Data? {
        guard installPublicKey.count == DeviceEnrollConstants.installPubkeyBytes else { return nil }
        let masked = u32(ts)
        var out = Data(DeviceEnrollConstants.timedDomain.utf8)
        out.append(UInt8((masked >> 24) & 0xFF))
        out.append(UInt8((masked >> 16) & 0xFF))
        out.append(UInt8((masked >> 8) & 0xFF))
        out.append(UInt8(masked & 0xFF))
        out.append(installPublicKey)
        return out.count == DeviceEnrollConstants.timedPreimageBytes ? out : nil
    }

    /// `ts & 0xFFFFFFFF` — the server's own u32 view of the field.
    public static func u32(_ ts: UInt64) -> UInt64 {
        ts & 0xFFFF_FFFF
    }

    // MARK: - Hex (§5.0: lowercase, 64/128 chars — never base64, never uppercase, never 33 bytes with a prefix)

    /// 32 raw bytes → 64 lowercase hex, or nil for a wrong length.
    public static func installPubkeyHex(_ installPublicKey: Data) -> String? {
        guard installPublicKey.count == DeviceEnrollConstants.installPubkeyBytes else { return nil }
        return hex(installPublicKey)
    }

    public static func isInstallPubkeyHex(_ value: String) -> Bool {
        isLowercaseHex(value, bytes: DeviceEnrollConstants.installPubkeyBytes)
    }

    public static func isSignatureHex(_ value: String) -> Bool {
        isLowercaseHex(value, bytes: DeviceEnrollConstants.signatureBytes)
    }

    /// Exactly `2 * bytes` ASCII `0-9a-f`. Uppercase is not accepted: the server's regexes are `[0-9a-f]`.
    public static func isLowercaseHex(_ value: String, bytes: Int) -> Bool {
        guard value.utf8.count == bytes * 2 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    /// Lowercase hex → bytes, or nil when the string is not lowercase hex of even length. The mirror of `hex`,
    /// used to read the fixture and the `frame_hex`-style fields; local for the same reason as `hex`.
    public static func data(hex: String) -> Data? {
        let utf8 = Array(hex.utf8)
        guard utf8.count % 2 == 0 else { return nil }
        func nibble(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: return byte - 0x30        // 0-9
            case 0x61...0x66: return byte - 0x61 + 10   // a-f
            default: return nil                          // uppercase is not the wire spelling
            }
        }
        var out = Data(capacity: utf8.count / 2)
        var index = 0
        while index < utf8.count {
            guard let hi = nibble(utf8[index]), let lo = nibble(utf8[index + 1]) else { return nil }
            out.append((hi << 4) | lo)
            index += 2
        }
        return out
    }

    /// Lowercase hex. Local to this file so the module still compiles on a box with no CoreBluetooth
    /// (`IdentityCodec.swift`, which also has `Data.hexString`, pulls `BLEConstants` in).
    public static func hex(_ data: Data) -> String {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(alphabet[Int(byte >> 4)])
            out.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - Request body

    /// The body, byte for byte: `{"install_pubkey":"<64>","sig":"<128>","ts":<int>}`.
    ///
    /// Built as a string rather than through `JSONEncoder` for two reasons: the order and the formatting are then
    /// fixed (a shared fixture can compare them exactly, which is what `tools/ios/device_enroll_wire.test.mjs`
    /// does), and a `UInt64` can never come out as `1e+09` or as a float. Only hex digits and a decimal integer
    /// reach it, so no escaping is possible.
    public static func requestBody(installPubkeyHex: String, ts: UInt64, sigHex: String) -> Data? {
        guard isInstallPubkeyHex(installPubkeyHex), isSignatureHex(sigHex) else { return nil }
        let json = "{\"install_pubkey\":\"\(installPubkeyHex)\",\"sig\":\"\(sigHex)\",\"ts\":\(u32(ts))}"
        return json.data(using: .utf8)
    }

    // MARK: - 201 body

    /// `{enrolled, install_pubkey, device_token, token_kind}`. Deliberately no `token` field: a `token` in the 201
    /// means "the server minted a credential", which §5.0 [RULED] removed — that is why `bearerIsInstallPubkey`
    /// requires the kind AND our own pubkey under the historical `device_token` name.
    public static func parseEnrolled(_ body: Data) -> DeviceEnrollBearer? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        guard let enrolled = object["enrolled"] as? Bool, enrolled else { return nil }
        guard let pubkey = (object["install_pubkey"] as? String)?.lowercased(),
              isInstallPubkeyHex(pubkey) else { return nil }
        let deviceToken = (object["device_token"] as? String)?.lowercased() ?? pubkey
        let kind = object["token_kind"] as? String ?? ""
        // An opaque-token answer (an older build of the server) is not an enrollment this client can present:
        // the bearer would be a secret that expires, and this install never stored one.
        guard deviceToken == pubkey, kind == DeviceEnrollConstants.tokenKindInstallPubkey else { return nil }
        return DeviceEnrollBearer(installPubkeyHex: pubkey, tokenKind: kind)
    }

    /// The server's `error` word, for log lines and tests. Never user-visible.
    public static func errorCode(_ body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["error"] as? String
    }

    // MARK: - Status mapping (§5.0)

    /// One place that turns an HTTP answer into the contract's vocabulary.
    /// - Parameter expectedPubkeyHex: the pubkey we enrolled, so a 201 that names a different key is refused.
    public static func outcome(
        status: Int,
        body: Data,
        expectedPubkeyHex: String
    ) -> DeviceEnrollOutcome {
        switch status {
        case 201:
            guard let bearer = parseEnrolled(body), bearer.installPubkeyHex == expectedPubkeyHex else {
                return .refused(.badResponse)
            }
            return .enrolled(bearer)
        case 409:
            // Not a shape this server mints; a proxy or an older deployment telling us the row already exists.
            // The bearer is our own pubkey either way, so the device surface is usable.
            return .alreadyEnrolled(DeviceEnrollBearer(installPubkeyHex: expectedPubkeyHex, tokenKind: ""))
        case 400:
            switch errorCode(body) {
            case "ts_out_of_range": return .refused(.clockSkew)
            case "invalid_install_pubkey": return .refused(.invalidInstallPubkey)
            case "invalid_signature": return .refused(.badSignature)
            default: return .refused(.server(status: status, error: errorCode(body)))
            }
        case 401:
            return .refused(.badSignature)
        case 429:
            return .refused(.rateLimited)
        default:
            return .refused(.server(status: status, error: errorCode(body)))
        }
    }
}

/// The signed request, as a value: what was signed, what goes on the wire, and the credential to present
/// afterwards. `AppState`'s enroller builds it; tests assert its bytes.
public struct DeviceEnrollRequest: Equatable, Sendable {
    public let installPubkeyHex: String
    public let ts: UInt64
    public let sigHex: String
    /// The exact 56 bytes the signature covers (kept so a failure can name them).
    public let signedBytes: Data

    /// - Parameters:
    ///   - installPublicKey: the 32 raw bytes of the install (LOW-6 anonymous report) key.
    ///   - sign: Ed25519 over `signedBytes`. Injected so this type needs no CryptoKit.
    /// - Returns: nil when the key length is wrong or the signer returns something that is not a 64-byte signature.
    public init?(
        installPublicKey: Data,
        ts: UInt64,
        sign: (Data) throws -> Data
    ) {
        guard let pubkeyHex = DeviceEnrollment.installPubkeyHex(installPublicKey),
              let signedBytes = DeviceEnrollment.timedSignedBytes(ts: ts, installPublicKey: installPublicKey),
              let signature = try? sign(signedBytes),
              signature.count == DeviceEnrollConstants.signatureBytes else { return nil }
        self.installPubkeyHex = pubkeyHex
        self.ts = DeviceEnrollment.u32(ts)
        self.sigHex = DeviceEnrollment.hex(signature)
        self.signedBytes = signedBytes
    }

    /// `{"install_pubkey":"…","sig":"…","ts":…}` — the bytes that go in the POST body.
    public var jsonBody: Data? {
        DeviceEnrollment.requestBody(installPubkeyHex: installPubkeyHex, ts: ts, sigHex: sigHex)
    }
}
