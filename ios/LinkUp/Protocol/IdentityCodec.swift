import Foundation

// MARK: - Data Hex Helpers

extension Data {
    /// Initializes `Data` from a hexadecimal string (even length, ASCII hex digits).
    public init?(hexString: String) {
        let utf8 = Array(hexString.utf8)
        guard utf8.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(utf8.count / 2)

        var index = 0
        while index < utf8.count {
            guard let hi = Self.hexNibble(utf8[index]),
                  let lo = Self.hexNibble(utf8[index + 1]) else {
                return nil
            }
            bytes.append((hi << 4) | lo)
            index += 2
        }
        self.init(bytes)
    }

    /// Lowercase hexadecimal string representation.
    public var hexString: String {
        let alphabet: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for byte in self {
            out.append(alphabet[Int(byte >> 4)])
            out.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexNibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 48...57:  return ascii - 48       // '0'...'9'
        case 65...70:  return ascii - 65 + 10  // 'A'...'F'
        case 97...102: return ascii - 97 + 10  // 'a'...'f'
        default:       return nil
        }
    }

    /// Unpadded RFC 4648 §5 base64url encoding (no `=` padding).
    public func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict unpadded RFC 4648 §5 base64url decoder. Rejects `=`, `+`, `/`, whitespace,
    /// non-base64url characters, invalid lengths, and non-canonical trailing bits.
    public init?(base64URLUnpadded string: String) {
        guard !string.isEmpty, string.count % 4 != 1 else { return nil }
        for byte in string.utf8 {
            let isValid = (byte >= 65 && byte <= 90)   // A-Z
                || (byte >= 97 && byte <= 122)         // a-z
                || (byte >= 48 && byte <= 57)          // 0-9
                || byte == 45                          // '-'
                || byte == 95                          // '_'
            if !isValid {
                return nil
            }
        }
        var standard = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder > 0 {
            standard.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let decoded = Data(base64Encoded: standard),
              decoded.base64URLEncodedString() == string else {
            return nil
        }
        self = decoded
    }
}

// MARK: - PeerIdentity (§2, §3.2, §9.6)

public enum PeerIdentityError: Error, Equatable, Sendable {
    case invalidUserId
    case invalidDisplayName
    case invalidLength(Int)
}

public struct PeerIdentity: Equatable, Hashable, Sendable {
    public let userId: Data
    public let displayName: String

    /// Creates a validated `PeerIdentity`, truncating `displayName` at a UTF-8 code-point boundary to <= 32 bytes.
    public init(userId: Data, displayName: String) throws {
        guard Self.isValidUserId(userId) else {
            throw PeerIdentityError.invalidUserId
        }
        let truncated = Self.truncateDisplayName(displayName)
        guard !truncated.isEmpty else {
            throw PeerIdentityError.invalidDisplayName
        }
        self.userId = userId
        self.displayName = truncated
    }

    /// Returns true iff `data` is 8 bytes and neither all-`0x00` nor all-`0xFF`.
    public static func isValidUserId(_ data: Data) -> Bool {
        data.count == BLEConstants.userIdLength
            && data != BLEConstants.zeroId
            && data != BLEConstants.broadcastId
    }

    /// Generates an 8-byte cryptographically random `user_id` (never all-`00`, never all-`ff`).
    public static func generateRandomUserId() -> Data {
        var rng = SystemRandomNumberGenerator()
        while true {
            var bytes = [UInt8](repeating: 0, count: BLEConstants.userIdLength)
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
            }
            let data = Data(bytes)
            if isValidUserId(data) {
                return data
            }
        }
    }

    /// Truncates a string to at most `maxBytes` UTF-8 bytes on a Unicode scalar (code-point) boundary (§2).
    public static func truncateDisplayName(
        _ name: String,
        maxBytes: Int = BLEConstants.maxDisplayNameBytes
    ) -> String {
        guard maxBytes > 0 else { return "" }
        var result = String.UnicodeScalarView()
        var byteCount = 0
        for scalar in name.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > maxBytes {
                break
            }
            result.append(scalar)
            byteCount += scalarBytes
        }
        return String(result)
    }

    /// First 4 bytes of `userId` in lowercase hex, used as Hop Trace display fallback (§6.3).
    public var shortHexId: String {
        Data(userId.prefix(4)).hexString
    }

    /// Encodes `IDENTITY` characteristic value: `user_id (8B) || name_len (1B) || UTF-8 name` (§3.2).
    public func encode() -> Data {
        let nameBytes = Data(displayName.utf8)
        var out = Data()
        out.reserveCapacity(BLEConstants.userIdLength + 1 + nameBytes.count)
        out.append(userId)
        out.append(UInt8(nameBytes.count))
        out.append(nameBytes)
        return out
    }

    /// Decodes an `IDENTITY` characteristic value (§3.2, §9.6).
    public static func decode(_ data: Data) throws -> PeerIdentity {
        guard data.count >= BLEConstants.minIdentityValueBytes,
              data.count <= BLEConstants.maxIdentityValueBytes else {
            throw PeerIdentityError.invalidLength(data.count)
        }
        let bytes = [UInt8](data)
        let userId = Data(bytes[0..<BLEConstants.userIdLength])
        guard isValidUserId(userId) else {
            throw PeerIdentityError.invalidUserId
        }
        let nameLen = Int(bytes[BLEConstants.userIdLength])
        guard nameLen >= BLEConstants.minDisplayNameBytes,
              nameLen <= BLEConstants.maxDisplayNameBytes else {
            throw PeerIdentityError.invalidDisplayName
        }
        guard bytes.count == BLEConstants.userIdLength + 1 + nameLen else {
            throw PeerIdentityError.invalidLength(bytes.count)
        }
        let nameData = Data(bytes[(BLEConstants.userIdLength + 1)..<bytes.count])
        guard let name = String(data: nameData, encoding: .utf8), !name.isEmpty else {
            throw PeerIdentityError.invalidDisplayName
        }
        return try PeerIdentity(userId: userId, displayName: name)
    }
}

public enum IdentityCodec {
    public static func encode(_ identity: PeerIdentity) -> Data {
        identity.encode()
    }

    public static func decode(_ data: Data) -> PeerIdentity? {
        try? PeerIdentity.decode(data)
    }
}

// MARK: - QR Payloads (§8)

public enum QRPayloadError: Error, Equatable, Sendable {
    case invalidURI
    case unsupportedScheme(String)
    case unsupportedHost(String)
    case unsupportedVersion(String)
    case missingParameter(String)
    case invalidParameter(String)
}

public enum QRPayload: Equatable, Sendable {
    case pair(userId: Data, displayName: String)
    case pairV2(userId: Data, displayName: String, x25519PublicKey: Data, ed25519PublicKey: Data, token: Data)
    case organizer(keyId: UInt8, publicKey: Data, label: String)

    /// Convenience encoder for v1.3 `linkup://pair?v=2` QR URIs (§8.1).
    public static func encodePairV2URI(
        userId: Data,
        displayName: String,
        x25519PublicKey: Data,
        ed25519PublicKey: Data,
        token: Data
    ) -> String {
        QRPayload.pairV2(
            userId: userId,
            displayName: displayName,
            x25519PublicKey: x25519PublicKey,
            ed25519PublicKey: ed25519PublicKey,
            token: token
        ).encodeURI()
    }

    /// Encodes the QR payload URI using strict RFC 3986 percent-encoding (`%20` for space, never `+`).
    public func encodeURI() -> String {
        switch self {
        case let .pair(userId, displayName):
            let truncated = PeerIdentity.truncateDisplayName(displayName)
            let encodedName = Self.rfc3986PercentEncode(truncated)
            return "linkup://pair?v=1&id=\(userId.hexString)&n=\(encodedName)"

        case let .pairV2(userId, displayName, x25519PublicKey, ed25519PublicKey, token):
            let truncated = PeerIdentity.truncateDisplayName(displayName)
            let encodedName = Self.rfc3986PercentEncode(truncated)
            let pkB64 = x25519PublicKey.base64URLEncodedString()
            let ikB64 = ed25519PublicKey.base64URLEncodedString()
            let tB64 = token.base64URLEncodedString()
            return "linkup://pair?v=2&id=\(userId.hexString)&n=\(encodedName)&pk=\(pkB64)&ik=\(ikB64)&t=\(tB64)"

        case let .organizer(keyId, publicKey, label):
            let encodedLabel = Self.rfc3986PercentEncode(label)
            return "linkup://org?v=1&kid=\(keyId)&pk=\(publicKey.hexString)&l=\(encodedLabel)"
        }
    }

    /// Parses and validates a `linkup://pair` (v1 or v2) or `linkup://org` (v1) QR URI (§8).
    public static func decodeURI(_ uri: String) throws -> QRPayload {
        guard let schemeRange = uri.range(of: "://") else {
            throw QRPayloadError.invalidURI
        }
        let scheme = String(uri[..<schemeRange.lowerBound])
        guard scheme == "linkup" else {
            throw QRPayloadError.unsupportedScheme(scheme)
        }

        let remainder = uri[schemeRange.upperBound...]
        guard let queryIdx = remainder.firstIndex(of: "?") else {
            throw QRPayloadError.invalidURI
        }
        let host = String(remainder[..<queryIdx])
        let rawQuery = String(remainder[remainder.index(after: queryIdx)...])

        let params = try parseQueryParameters(rawQuery)

        guard let version = params["v"] else {
            throw QRPayloadError.missingParameter("v")
        }

        switch host {
        case "pair":
            guard version == "1" || version == "2" else {
                throw QRPayloadError.unsupportedVersion(version)
            }
            guard let idHex = params["id"] else {
                throw QRPayloadError.missingParameter("id")
            }
            guard idHex.count == BLEConstants.userIdLength * 2,
                  idHex == idHex.lowercased(),
                  let userId = Data(hexString: idHex),
                  PeerIdentity.isValidUserId(userId) else {
                throw QRPayloadError.invalidParameter("id")
            }
            guard let rawName = params["n"] else {
                throw QRPayloadError.missingParameter("n")
            }
            guard !rawName.contains("+"),
                  !rawName.contains(" "),
                  let decodedName = rfc3986PercentDecode(rawName),
                  !decodedName.isEmpty,
                  decodedName.utf8.count <= BLEConstants.maxDisplayNameBytes else {
                throw QRPayloadError.invalidParameter("n")
            }
            if version == "1" {
                return .pair(userId: userId, displayName: decodedName)
            }
            // v=2 requires pk (43 b64url -> 32 B), ik (43 b64url -> 32 B), t (22 b64url -> 16 B)
            guard let pkStr = params["pk"] else {
                throw QRPayloadError.missingParameter("pk")
            }
            guard pkStr.count == 43,
                  let xpk = Data(base64URLUnpadded: pkStr),
                  xpk.count == 32 else {
                throw QRPayloadError.invalidParameter("pk")
            }
            guard let ikStr = params["ik"] else {
                throw QRPayloadError.missingParameter("ik")
            }
            guard ikStr.count == 43,
                  let ik = Data(base64URLUnpadded: ikStr),
                  ik.count == 32 else {
                throw QRPayloadError.invalidParameter("ik")
            }
            guard let tokenStr = params["t"] else {
                throw QRPayloadError.missingParameter("t")
            }
            guard tokenStr.count == 22,
                  let token = Data(base64URLUnpadded: tokenStr),
                  token.count == 16 else {
                throw QRPayloadError.invalidParameter("t")
            }
            return .pairV2(
                userId: userId,
                displayName: decodedName,
                x25519PublicKey: xpk,
                ed25519PublicKey: ik,
                token: token
            )

        case "org":
            guard version == "1" else {
                throw QRPayloadError.unsupportedVersion(version)
            }
            guard let kidStr = params["kid"] else {
                throw QRPayloadError.missingParameter("kid")
            }
            guard !kidStr.isEmpty,
                  kidStr.utf8.allSatisfy({ (48...57).contains($0) }),
                  let keyId = UInt8(kidStr) else {
                throw QRPayloadError.invalidParameter("kid")
            }
            guard let pkHex = params["pk"] else {
                throw QRPayloadError.missingParameter("pk")
            }
            guard pkHex.count == BLEConstants.publicKeySize * 2,
                  pkHex == pkHex.lowercased(),
                  let publicKey = Data(hexString: pkHex) else {
                throw QRPayloadError.invalidParameter("pk")
            }
            guard let rawLabel = params["l"] else {
                throw QRPayloadError.missingParameter("l")
            }
            guard !rawLabel.contains("+"),
                  !rawLabel.contains(" "),
                  let decodedLabel = rfc3986PercentDecode(rawLabel),
                  !decodedLabel.isEmpty else {
                throw QRPayloadError.invalidParameter("l")
            }
            return .organizer(keyId: keyId, publicKey: publicKey, label: decodedLabel)

        default:
            throw QRPayloadError.unsupportedHost(host)
        }
    }

    // MARK: - RFC 3986 Percent-Encoding (§8)

    /// Encodes all bytes outside RFC 3986 unreserved (`ALPHA / DIGIT / "-" / "." / "_" / "~"`).
    /// Space is encoded as `%20`, never `+`.
    public static func rfc3986PercentEncode(_ string: String) -> String {
        let hex: [UInt8] = Array("0123456789ABCDEF".utf8)
        var out = [UInt8]()
        out.reserveCapacity(string.utf8.count * 2)
        for byte in string.utf8 {
            if isRFC3986Unreserved(byte) {
                out.append(byte)
            } else {
                out.append(0x25) // '%'
                out.append(hex[Int(byte >> 4)])
                out.append(hex[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Strictly decodes RFC 3986 `%XX` sequences as UTF-8 bytes (`+` is NOT treated as space).
    public static func rfc3986PercentDecode(_ string: String) -> String? {
        let utf8 = Array(string.utf8)
        var decoded = [UInt8]()
        decoded.reserveCapacity(utf8.count)

        var i = 0
        while i < utf8.count {
            let b = utf8[i]
            if b == 0x25 { // '%'
                guard i + 2 < utf8.count,
                      let hi = hexVal(utf8[i + 1]),
                      let lo = hexVal(utf8[i + 2]) else {
                    return nil
                }
                decoded.append((hi << 4) | lo)
                i += 3
            } else {
                decoded.append(b)
                i += 1
            }
        }
        return String(bytes: decoded, encoding: .utf8)
    }

    private static func parseQueryParameters(_ rawQuery: String) throws -> [String: String] {
        guard !rawQuery.isEmpty else {
            throw QRPayloadError.invalidURI
        }
        var params = [String: String]()
        for part in rawQuery.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eqIdx = part.firstIndex(of: "=") else {
                throw QRPayloadError.invalidURI
            }
            let key = String(part[..<eqIdx])
            let value = String(part[part.index(after: eqIdx)...])
            guard !key.isEmpty else {
                throw QRPayloadError.invalidURI
            }
            params[key] = value
        }
        return params
    }

    private static func isRFC3986Unreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x41...0x5A, // A-Z
             0x61...0x7A, // a-z
             0x30...0x39, // 0-9
             0x2D,        // '-'
             0x2E,        // '.'
             0x5F,        // '_'
             0x7E:        // '~'
            return true
        default:
            return false
        }
    }

    private static func hexVal(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 48...57:  return ascii - 48
        case 65...70:  return ascii - 65 + 10
        case 97...102: return ascii - 97 + 10
        default:       return nil
        }
    }
}
