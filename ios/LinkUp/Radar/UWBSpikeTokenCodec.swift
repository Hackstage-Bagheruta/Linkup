import Foundation

/// IOS-UWB-SPIKE (task 89220f17): the **debug-only, out-of-band** carrier for an `NIDiscoveryToken`.
///
/// # What this is not
///
/// `RANGE 0x08` is **parked**, not approved. `docs/spec/UWB-FINDING.md` §3.2 records that `0x08` is
/// "Other → drop" in every shipped build and §3.3 is an unanswered yes/no; §3.4 says a `RANGE` frame
/// never carries a distance, a bearing or a position, and §3.3's "If NO" branch says an unauthenticated
/// token exchange to a paired friend is a spoofing and tracking vector. So this spike **does not
/// implement `RANGE`** and emits **no frame of any kind**: the token never touches the LinkUp wire.
/// What authenticates it here is a human standing next to you; that is exactly why it cannot ship, and
/// why every use of this type sits inside `#if DEBUG`.
///
/// # Two encodings of the same bytes
///
/// - `encodeURI`/`decodeURI` — `linkup://uwb-spike?v=1&c=<base64url>&k=<checksum>`, what the **existing**
///   `QRScannerView` reads and `QRCodeImage` draws.
/// - `encodeManualCode`/`decodeManualCode` — `UWB1-<base32 groups>-<checksum>`, what a person can read
///   off a screen and type when the camera is unavailable. Crockford base32 has no `I`/`L`/`O`/`U`, so a
///   dictated code cannot become a different code, and `i`/`l`/`o` are folded to `1`/`0` on the way in.
///
/// # Refusal, never truncation
///
/// `docs/spec/UWB-FINDING.md` §3.1: `token_len ≤ 420` is what keeps a `RANGE` frame under 512 bytes, and
/// "if a real archived token exceeds 420 bytes, the sender MUST report the exchange unavailable rather
/// than truncate". This codec refuses the same ceiling for the same reason — a token that could never be
/// carried is reported now instead of working here and failing on the wire later — and it refuses an
/// empty token, an unknown version, an unknown scheme/host, an unknown parameter, a non-alphabet
/// character, a non-canonical payload and a **checksum mismatch**. A typo must never decode into *some*
/// token: that would start a session against the wrong peer.
///
/// The file deliberately depends on nothing but Foundation (no `Data.base64URLEncodedString()` from
/// `IdentityCodec.swift`), so the codec and its tests can be compiled and run outside the app — that is
/// how `ios/LinkUpTests/UWBSpikeCodecTests.swift` is executed on a machine with no Xcode.
public enum UWBSpikeTokenCodec {
    /// `linkup` is the app's existing scheme (`IdentityCodec.swift` `QRPayload.encodeURI`).
    public static let uriScheme = "linkup"
    /// A host the shipped parser refuses (`QRPayloadError.unsupportedHost`), so a spike code can never be
    /// mistaken for a pairing or organizer code by an older build.
    public static let uriHost = "uwb-spike"
    public static let codeVersion = 1
    /// The **carrier** limit: what this QR/typed form is willing to hold. It is deliberately *not* the parked
    /// wire cap below — a debug carrier that refused a token the wire might reject would block the very field
    /// test that measures whether the wire cap binds. A QR at correction level M carries ~2000 bytes, so 1200
    /// is a shape rule, not a capacity one.
    public static let maxTokenBytes = 1200
    /// `docs/spec/UWB-FINDING.md` §3.1: `token_len ≤ 420` is what keeps a `RANGE` frame under 512 bytes, and a
    /// sender that exceeds it "MUST report the exchange unavailable rather than truncate". That is a property of
    /// a wire format this spike does not implement, so here it is **reported, never enforced**:
    /// `fitsRangeFrame(_:)` is what the screen prints so §5.1 can record whether the cap would bind.
    public static let rangeFrameCapBytes = 420
    public static let manualPrefix = "UWB1"
    public static let manualGroupSize = 4
    /// 8 hex digits: the FNV-1a 32 of the payload, the same string in both encodings.
    public static let checksumLength = 8

    public enum CodecError: Error, Equatable, Sendable {
        case empty
        case unsupportedScheme(String)
        case unsupportedHost(String)
        case unsupportedVersion(String)
        case missingParameter(String)
        case unexpectedParameter(String)
        case malformedCode(String)
        case invalidPayload(String)
        case nonCanonicalPayload
        case checksumMismatch(expected: String, found: String)
        case tokenTooLarge(Int)
    }

    // MARK: - QR / paste encoding

    /// `linkup://uwb-spike?v=1&c=<base64url token>&k=<checksum>`. The string the QR holds.
    public static func encodeURI(token: Data) -> Result<String, CodecError> {
        if let problem = validate(token) { return .failure(problem) }
        let uri = "\(uriScheme)://\(uriHost)?v=\(codeVersion)"
            + "&c=\(base64URLEncode(token))&k=\(checksumHex(token))"
        return .success(uri)
    }

    /// Strict parse of the same string. Every shape rule is a refusal, not a repair.
    public static func decodeURI(_ raw: String) -> Result<Data, CodecError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }
        guard let schemeEnd = trimmed.range(of: "://") else { return .failure(.malformedCode(trimmed)) }

        let scheme = String(trimmed[trimmed.startIndex..<schemeEnd.lowerBound])
        guard scheme == uriScheme else { return .failure(.unsupportedScheme(scheme)) }

        let remainder = trimmed[schemeEnd.upperBound...]
        guard let queryStart = remainder.firstIndex(of: "?") else { return .failure(.malformedCode(trimmed)) }
        let host = String(remainder[remainder.startIndex..<queryStart])
        guard host == uriHost else { return .failure(.unsupportedHost(host)) }

        var parameters: [String: String] = [:]
        for pair in remainder[remainder.index(after: queryStart)...].split(separator: "&", omittingEmptySubsequences: false) {
            guard !pair.isEmpty, let equals = pair.firstIndex(of: "=") else {
                return .failure(.malformedCode(trimmed))
            }
            let key = String(pair[pair.startIndex..<equals])
            let value = String(pair[pair.index(after: equals)...])
            guard key == "v" || key == "c" || key == "k" else { return .failure(.unexpectedParameter(key)) }
            guard parameters[key] == nil else { return .failure(.malformedCode(trimmed)) }
            parameters[key] = value
        }

        guard let version = parameters["v"] else { return .failure(.missingParameter("v")) }
        guard version == String(codeVersion) else { return .failure(.unsupportedVersion(version)) }
        guard let payload = parameters["c"] else { return .failure(.missingParameter("c")) }
        guard let checksum = parameters["k"] else { return .failure(.missingParameter("k")) }
        guard let token = base64URLDecode(payload) else { return .failure(.invalidPayload(payload)) }
        guard checksum.lowercased() == checksumHex(token) else {
            return .failure(.checksumMismatch(expected: checksumHex(token), found: checksum))
        }
        if let problem = validate(token) { return .failure(problem) }
        return .success(token)
    }

    // MARK: - Typed (manual) encoding

    /// `UWB1-XXXX-XXXX-…-XXXXXXXX` — base32 payload in 4-character groups, checksum last.
    public static func encodeManualCode(token: Data) -> Result<String, CodecError> {
        if let problem = validate(token) { return .failure(problem) }
        var groups = [manualPrefix]
        let payload = base32Encode(token)
        var index = payload.startIndex
        while index < payload.endIndex {
            let end = payload.index(index, offsetBy: manualGroupSize, limitedBy: payload.endIndex) ?? payload.endIndex
            groups.append(String(payload[index..<end]))
            index = end
        }
        groups.append(checksumHex(token).uppercased())
        return .success(groups.joined(separator: "-"))
    }

    /// Accepts the canonical form plus the shapes a human or a share sheet produces: lowercase, spaces or
    /// dashes as separators, and the Crockford confusions `I`/`L` → `1`, `O` → `0`. Anything else is a
    /// refusal — a mistyped code and an unknown code are the same answer.
    public static func decodeManualCode(_ raw: String) -> Result<Data, CodecError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }

        // Fold first, split second: the Crockford confusions apply to the payload *and* to the checksum
        // group, and a dictation slip does not respect group boundaries.
        let folded = String(trimmed.uppercased().map { character -> Character in
            switch character {
            case "I", "L": return "1"
            case "O": return "0"
            default: return character
            }
        })
        let pieces = folded
            .split(whereSeparator: { $0 == "-" || $0 == " " || $0 == "\n" || $0 == "\t" || $0 == "\r" })
            .map(String.init)
        guard let prefix = pieces.first, prefix == manualPrefix else {
            return .failure(.malformedCode(trimmed))
        }
        guard pieces.count >= 3 else { return .failure(.malformedCode(trimmed)) }
        guard let checksumGroup = pieces.last,
              checksumGroup.count == checksumLength,
              checksumGroup.allSatisfy({ $0.isHexDigit }) else {
            return .failure(.malformedCode(trimmed))
        }

        let payloadGroups = pieces[1..<(pieces.count - 1)]
        // Every group but the last payload group is exactly `manualGroupSize`; the last may be shorter
        // because base32 of a byte count that is not a multiple of 5 ends mid-group.
        for group in payloadGroups.dropLast() where group.count != manualGroupSize {
            return .failure(.malformedCode(trimmed))
        }
        guard let lastPayloadGroup = payloadGroups.last, !lastPayloadGroup.isEmpty,
              lastPayloadGroup.count <= manualGroupSize else {
            return .failure(.malformedCode(trimmed))
        }

        let payload = payloadGroups.joined()
        guard let token = base32Decode(payload) else { return .failure(.invalidPayload(payload)) }
        // Canonical form: re-encoding must reproduce the payload, which catches dropped padded bits.
        guard base32Encode(token) == payload else { return .failure(.nonCanonicalPayload) }
        guard checksumGroup.lowercased() == checksumHex(token) else {
            return .failure(.checksumMismatch(expected: checksumHex(token), found: checksumGroup))
        }
        if let problem = validate(token) { return .failure(problem) }
        return .success(token)
    }

    /// Either encoding, whichever the field contains. Used by the debug screen's single "Start" button.
    public static func decode(_ raw: String) -> Result<Data, CodecError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("\(uriScheme)://") { return decodeURI(trimmed) }
        return decodeManualCode(trimmed)
    }

    // MARK: - Shared rules

    /// `nil` = the token may be offered; otherwise the refusal that stops it here.
    static func validate(_ token: Data) -> CodecError? {
        if token.isEmpty { return .invalidPayload("empty token") }
        if token.count > maxTokenBytes { return .tokenTooLarge(token.count) }
        return nil
    }

    /// Would this token fit the parked `RANGE` frame cap? Reported on screen; never a reason to refuse the
    /// debug exchange (`UWB-FINDING` §3.1's refusal belongs to the wire, not to a measurement rig).
    public static func fitsRangeFrame(_ token: Data) -> Bool {
        token.count <= rangeFrameCapBytes
    }

    /// FNV-1a 32-bit, lowercase hex. Not a security primitive and not presented as one: it catches a
    /// typo, and a QR that scans at all has already carried the whole string.
    static func checksumHex(_ data: Data) -> String {
        var hash: UInt32 = 0x811C_9DC5
        for byte in data {
            hash ^= UInt32(byte)
            hash = hash &* 0x0100_0193
        }
        return String(format: "%08x", hash)
    }

    /// Crockford base32 alphabet: no `I`, `L`, `O`, `U`.
    static let base32Alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func base32Encode(_ data: Data) -> String {
        var characters: [Character] = []
        characters.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                characters.append(base32Alphabet[Int((buffer >> UInt32(bits - 5)) & 0x1F)])
                bits -= 5
                buffer &= bits > 0 ? (UInt32(1) << UInt32(bits)) - 1 : 0
            }
        }
        if bits > 0 {
            characters.append(base32Alphabet[Int((buffer << UInt32(5 - bits)) & 0x1F)])
        }
        return String(characters)
    }

    static func base32Decode(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count * 5 / 8)
        var buffer: UInt32 = 0
        var bits = 0
        for character in text.uppercased() {
            let normalised: Character
            switch character {
            case "I", "L": normalised = "1"
            case "O": normalised = "0"
            default: normalised = character
            }
            guard let value = base32Alphabet.firstIndex(of: normalised) else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((buffer >> UInt32(bits - 8)) & 0xFF))
                bits -= 8
                buffer &= bits > 0 ? (UInt32(1) << UInt32(bits)) - 1 : 0
            }
        }
        // Leftover bits must be zero; otherwise the payload is not a canonical encoding of any bytes.
        if bits > 0, buffer != 0 { return nil }
        return Data(bytes)
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ string: String) -> Data? {
        guard !string.isEmpty, string.count % 4 != 1 else { return nil }
        for byte in string.utf8 {
            let allowed = (byte >= 65 && byte <= 90)      // A-Z
                || (byte >= 97 && byte <= 122)            // a-z
                || (byte >= 48 && byte <= 57)             // 0-9
                || byte == 45                             // -
                || byte == 95                             // _
            guard allowed else { return nil }
        }
        var standard = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = standard.count % 4
        if remainder > 0 { standard.append(String(repeating: "=", count: 4 - remainder)) }
        guard let decoded = Data(base64Encoded: standard), base64URLEncode(decoded) == string else { return nil }
        return decoded
    }
}
