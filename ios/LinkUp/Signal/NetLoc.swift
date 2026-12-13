import CryptoKit
import Foundation

/// NET-LOC (docs/spec/RADAR-3.md §NET): the RADAR-3 `LOC` (0x04) ciphertext through an internet "blind mailbox".
/// The server only sees an opaque rotating mailbox id, a random `mid`, a timestamp and nonce || ciphertext || tag.
/// Pure functions; mirrors `core/netloc/netloc.mjs` and must pass `core/netloc/traces/netloc_vectors.json`.
public enum NetLoc {
    public static let version = 1
    public static let hkdfInfoPrefix = "linkup-netloc-v1"
    public static let mailboxLabel = "mbox"
    public static let epochSec: UInt32 = 900
    public static let epochGraceSec: UInt32 = 120
    public static let headerTtlSec: UInt16 = 60
    public static let putIntervalSec: UInt32 = 15
    public static let getIntervalSec: UInt32 = 15
    public static let reqPollIntervalSec: UInt32 = 60
    public static let reqWindowSec: UInt32 = 60
    public static let serverTtlSec: UInt32 = 120
    public static let skewSec: UInt32 = 300
    public static let nonceLen = 12
    public static let ctLen = 32

    /// UPLINK-IOS: NET-LOC is **opt-in**, no longer compiled off. It runs only while the user shares their
    /// position with friends nearby (§3, OFF by default) *and* turned on "Friend location over internet" (OFF by
    /// default, Android parity) *and* the build configures a host; `NetLocClient` applies exactly this rule
    /// (`CloudBackend.netLocEnabled`), so the two switches cannot drift.
    public static func netLocEnabled(shareLocationNearby: Bool, netLocationOptIn: Bool, baseURL: URL?) -> Bool {
        CloudBackend.netLocEnabled(shareLocationNearby: shareLocationNearby, netLocationOptIn: netLocationOptIn,
                                   baseURL: baseURL)
    }

    // MARK: - Mailbox (§NET.1)

    /// Directional mailbox key for frames src → dst (separate from the AEAD key `K_send`).
    public static func mailboxKey(shared: Data, srcId: Data, dstId: Data) -> SymmetricKey {
        var info = Data(hkdfInfoPrefix.utf8)
        info.append(srcId)
        info.append(dstId)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: shared),
            salt: PairingCrypto.orderedPairSalt(srcId, dstId),
            info: info,
            outputByteCount: 32
        )
    }

    public static func mailboxKey(
        myPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKey: Curve25519.KeyAgreement.PublicKey,
        srcId: Data,
        dstId: Data
    ) throws -> SymmetricKey {
        let shared = try myPrivateKey.sharedSecretFromKeyAgreement(with: peerPublicKey)
        let raw = shared.withUnsafeBytes { Data($0) }
        guard !raw.allSatisfy({ $0 == 0 }) else { throw PairingCryptoError.weakSharedSecret }
        return mailboxKey(shared: raw, srcId: srcId, dstId: dstId)
    }

    public static func epochOf(_ unixSec: UInt32) -> UInt32 { unixSec / epochSec }

    /// 32 lowercase hex chars: HMAC-SHA256(mailbox_key, "mbox" || u32_be(epoch))[0..16].
    public static func mailboxId(_ key: SymmetricKey, epoch: UInt32) -> String {
        var msg = Data(mailboxLabel.utf8)
        withUnsafeBytes(of: epoch.bigEndian) { msg.append(contentsOf: $0) }
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: key)
        return Data(mac).prefix(16).hexString
    }

    /// Current epoch, plus the previous one during the first 120 s of a new epoch.
    public static func readerEpochs(now: UInt32) -> [UInt32] {
        let e = epochOf(now)
        return now - e * epochSec < epochGraceSec && e > 0 ? [e, e - 1] : [e]
    }

    public static func isMailboxPath(_ path: String) -> Bool {
        let prefix = "/loc/"
        guard path.hasPrefix(prefix) else { return false }
        let id = path.dropFirst(prefix.count)
        return id.count == 32 && id.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    // MARK: - Body (§NET.2)

    public struct Body: Equatable, Sendable {
        public var v: Int
        public var mid: String
        public var ts: UInt32
        public var n: String
        public var c: String

        public init(v: Int = NetLoc.version, mid: String, ts: UInt32, n: String, c: String) {
            self.v = v
            self.mid = mid
            self.ts = ts
            self.n = n
            self.c = c
        }

        /// Canonical JSON for the PUT.
        public func jsonData() -> Data {
            let s = "{\"v\":\(v),\"mid\":\"\(mid)\",\"ts\":\(ts),\"n\":\"\(n)\",\"c\":\"\(c)\"}"
            return Data(s.utf8)
        }
    }

    public static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Strict unpadded base64url; nil unless the input is canonical.
    public static func unbase64url(_ s: String) -> Data? {
        guard s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b.append("=") }
        guard let d = Data(base64Encoded: b), base64url(d) == s else { return nil }
        return d
    }

    /// Shape check of a parsed JSON object (`validateBody`). Returns the body or the reference error string.
    public static func parseBody(_ object: Any?) -> Result<Body, NetLocError> {
        guard let o = object as? [String: Any] else { return .failure(.shape("body_type")) }
        guard Set(o.keys) == ["c", "mid", "n", "ts", "v"] else { return .failure(.shape("body_keys")) }
        guard let vNum = o["v"] as? NSNumber, !isBool(vNum), vNum.doubleValue == Double(version) else {
            return .failure(.shape("version"))
        }
        guard let mid = o["mid"] as? String, mid.count == 16,
              mid.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return .failure(.shape("mid"))
        }
        guard let tsNum = o["ts"] as? NSNumber, !isBool(tsNum),
              tsNum.doubleValue.rounded() == tsNum.doubleValue,
              tsNum.doubleValue >= 0, tsNum.doubleValue <= Double(UInt32.max) else {
            return .failure(.shape("ts"))
        }
        guard let n = o["n"] as? String, let nd = unbase64url(n), nd.count == nonceLen else {
            return .failure(.shape("nonce"))
        }
        guard let c = o["c"] as? String, let cd = unbase64url(c), cd.count == ctLen else {
            return .failure(.shape("ciphertext"))
        }
        return .success(Body(v: version, mid: mid, ts: tsNum.uint32Value, n: n, c: c))
    }

    public static func parseBody(json: Data) -> Result<Body, NetLocError> {
        parseBody(try? JSONSerialization.jsonObject(with: json))
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }

    /// `ts ∈ [now − 60 − 300, now + 300]` (SPEC §6.1 `LOC` rule).
    public static func isFresh(ts: UInt32, now: UInt32) -> Bool {
        UInt64(ts) + UInt64(headerTtlSec) + UInt64(skewSec) >= UInt64(now) && UInt64(ts) <= UInt64(now) + UInt64(skewSec)
    }

    // MARK: - Client policy (§NET.4)

    public struct DecisionInput: Equatable, Sendable {
        public var now: UInt32
        public var netEnabled: Bool
        public var online: Bool
        public var appForeground: Bool
        public var friendHasKey: Bool
        public var friendInBle: Bool
        public var sharingEnabled: Bool
        public var radarOpen: Bool
        public var netReqUntil: UInt32?
        public var ownFix: Radar3.OwnFixState?
        public var lastPutAt: UInt32?
        public var lastGetAt: UInt32?

        public init(
            now: UInt32, netEnabled: Bool, online: Bool, appForeground: Bool, friendHasKey: Bool,
            friendInBle: Bool, sharingEnabled: Bool, radarOpen: Bool, netReqUntil: UInt32?,
            ownFix: Radar3.OwnFixState?, lastPutAt: UInt32?, lastGetAt: UInt32?
        ) {
            self.now = now
            self.netEnabled = netEnabled
            self.online = online
            self.appForeground = appForeground
            self.friendHasKey = friendHasKey
            self.friendInBle = friendInBle
            self.sharingEnabled = sharingEnabled
            self.radarOpen = radarOpen
            self.netReqUntil = netReqUntil
            self.ownFix = ownFix
            self.lastPutAt = lastPutAt
            self.lastGetAt = lastGetAt
        }
    }

    public struct Put: Equatable, Sendable {
        public var flags: UInt8
        public var coords: Bool
    }

    public struct Decision: Equatable, Sendable {
        public var put: Put?
        public var get: Bool
        public var reason: String
    }

    public static func netDecision(_ s: DecisionInput) -> Decision {
        func none(_ r: String) -> Decision { Decision(put: nil, get: false, reason: r) }
        guard s.netEnabled else { return none("net_disabled") }
        guard s.online else { return none("offline") }
        guard s.appForeground else { return none("background") }
        guard s.friendHasKey else { return none("no_key") }
        guard !s.friendInBle else { return none("ble_in_range") }
        let requested = s.netReqUntil.map { s.now < $0 } ?? false
        let fixOk = s.ownFix?.isFresh == true
        let putDue = s.lastPutAt.map { s.now >= $0 && s.now - $0 >= putIntervalSec } ?? true
        var put: Put?
        if putDue && (s.radarOpen || requested) {
            let reqFlag: UInt8 = s.radarOpen ? LocPlaintext.flagReq : 0
            if s.sharingEnabled && fixOk {
                put = Put(flags: reqFlag, coords: true)
            } else if s.radarOpen {
                put = Put(flags: LocPlaintext.flagReq | LocPlaintext.flagNoFix, coords: false)
            }
        }
        var get = false
        if s.radarOpen {
            get = s.lastGetAt.map { s.now >= $0 && s.now - $0 >= getIntervalSec } ?? true
        } else if s.sharingEnabled {
            get = s.lastGetAt.map { s.now >= $0 && s.now - $0 >= reqPollIntervalSec } ?? true
        }
        let reason = put != nil || get ? "ok" : (s.radarOpen || requested || s.sharingEnabled ? "not_due" : "idle")
        return Decision(put: put, get: get, reason: reason)
    }

    public struct StopCandidate: Equatable, Sendable {
        public var id: Data
        public var hasKey: Bool
        public var lastCoordsPutAt: UInt32?
        public init(id: Data, hasKey: Bool, lastCoordsPutAt: UInt32?) {
            self.id = id
            self.hasKey = hasKey
            self.lastCoordsPutAt = lastCoordsPutAt
        }
    }

    /// Toggle ON → OFF: mailboxes that may still hold our coordinates (≤ 120 s) get one NET `FLAG_STOP`.
    public static func netStopTargets(now: UInt32, friends: [StopCandidate]) -> [Data] {
        friends.filter { f in
            guard f.hasKey, let t = f.lastCoordsPutAt else { return false }
            return now >= t ? now - t <= serverTtlSec : true
        }.map(\.id)
    }

    // MARK: - Receiver (§NET.4 rule 7)

    public struct Entry: Equatable, Sendable {
        public var netFix: Radar3.NetFix?
        public var netReqUntil: UInt32?
        public init(netFix: Radar3.NetFix? = nil, netReqUntil: UInt32? = nil) {
            self.netFix = netFix
            self.netReqUntil = netReqUntil
        }
    }

    public static func applyNet(_ prev: Entry?, _ p: LocPlaintext, createdAt: UInt32, now: UInt32) -> Entry {
        if p.isStop { return Entry() }
        var out = prev ?? Entry()
        if p.locFlags & LocPlaintext.flagReq != 0 { out.netReqUntil = now &+ reqWindowSec }
        if p.locFlags & LocPlaintext.flagNoFix == 0 {
            out.netFix = Radar3.NetFix(
                latitude: Double(p.latE7) / 1e7,
                longitude: Double(p.lonE7) / 1e7,
                accuracyMeters: Double(p.accuracyDm) / 10,
                createdAt: createdAt,
                rxAt: now
            )
        }
        return out
    }
}

public enum NetLocError: Error, Equatable, Sendable {
    /// `validateBody` error string (body_type, body_keys, version, mid, ts, nonce, ciphertext).
    case shape(String)
    case stale
    case badAEAD
    /// AEAD-valid but `loc_flags`/coordinates break SPEC v1.3.1 (seq not advanced).
    case invalidFlags(String)
    case replaySeq
    case unchangedMid
    case unauthorizedPeer
}

extension NetLocError {
    /// Reference error string (`openNetBody` in core/netloc/netloc.mjs).
    public var code: String {
        switch self {
        case let .shape(e): return e
        case .stale: return "stale"
        case .badAEAD: return "aead"
        case let .invalidFlags(e): return e
        case .replaySeq: return "replay_seq"
        case .unchangedMid: return "unchanged_mid"
        case .unauthorizedPeer: return "unauthorized_peer"
        }
    }
}

// MARK: - Crypto (§NET.3): the LOC frame without its header

extension NetLoc {
    /// The 38-byte `LOC` header rebuilt for NET (ttl_sec = 60), wrapped as a frame so the BLE AEAD code applies.
    public static func netFrame(mid: Data, ts: UInt32, srcId: Data, dstId: Data, payload: Data) -> LinkUpFrame {
        LinkUpFrame(
            type: .loc,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: mid,
            createdAt: ts,
            ttlSec: headerTtlSec,
            srcId: srcId,
            dstId: dstId,
            hopTrace: [],
            payload: payload,
            signature: nil
        )
    }

    /// Writer: seal one plaintext with `K_send` and return the PUT path + body (`sealNet`).
    public static func seal(
        key: SymmetricKey,
        mailboxKey: SymmetricKey,
        mid: Data,
        createdAt: UInt32,
        srcId: Data,
        dstId: Data,
        plaintext: LocPlaintext,
        nonce: Data? = nil
    ) throws -> (path: String, body: Body) {
        let placeholder = netFrame(mid: mid, ts: createdAt, srcId: srcId, dstId: dstId, payload: Data(count: 44))
        let payload = try PairingCrypto.encryptLocPayload(
            plaintext: plaintext,
            headerBytes: placeholder.headerBytes,
            key: key,
            nonce: nonce
        )
        let body = Body(
            mid: mid.hexString,
            ts: createdAt,
            n: base64url(payload.prefix(nonceLen)),
            c: base64url(payload.suffix(ctLen))
        )
        return ("/loc/" + mailboxId(mailboxKey, epoch: epochOf(createdAt)), body)
    }

    /// Reader: shape-checked body → plaintext (`openNetBody`). `srcId` = the friend, `dstId` = me.
    /// Replay (`seq`, shared with BLE) is checked by the caller.
    public static func open(
        key: SymmetricKey,
        body: Body,
        srcId: Data,
        dstId: Data,
        now: UInt32
    ) -> Result<LocPlaintext, NetLocError> {
        guard isFresh(ts: body.ts, now: now) else { return .failure(.stale) }
        guard let mid = Data(hexString: body.mid), let n = unbase64url(body.n), let c = unbase64url(body.c) else {
            return .failure(.shape("body_type"))
        }
        let frame = netFrame(mid: mid, ts: body.ts, srcId: srcId, dstId: dstId, payload: n + c)
        let bytes = [UInt8](frame.payload)
        let plaintext: LocPlaintext
        do {
            let box = try AES.GCM.SealedBox(
                nonce: try AES.GCM.Nonce(data: Data(bytes[0..<12])),
                ciphertext: Data(bytes[12..<28]),
                tag: Data(bytes[28..<44])
            )
            let raw = try AES.GCM.open(box, using: key, authenticating: frame.headerBytes)
            plaintext = try LocPlaintext.decode(raw)
        } catch {
            return .failure(.badAEAD)
        }
        if let err = plaintext.validationError { return .failure(.invalidFlags(err)) }
        return .success(plaintext)
    }
}
