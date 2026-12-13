import Foundation

// MARK: - Pairing Models & Outcomes (LOW-2, BLE-SPEC v1.3 §5.3, §7.4)

public struct PairedPeerResult: Equatable, Hashable, Sendable {
    public let userId: Data
    public let displayName: String
    public let ed25519PublicKey: Data
    public let x25519PublicKey: Data

    public init(
        userId: Data,
        displayName: String,
        ed25519PublicKey: Data,
        x25519PublicKey: Data
    ) {
        self.userId = userId
        self.displayName = displayName
        self.ed25519PublicKey = ed25519PublicKey
        self.x25519PublicKey = x25519PublicKey
    }
}

public struct ActiveQRToken: Equatable, Sendable {
    public let token: Data
    public let tokenHash: Data
    public let issuedAt: UInt32
    public let expiresAt: UInt32

    public init(token: Data, issuedAt: UInt32, ttlSec: UInt32 = 600) {
        self.token = token
        self.tokenHash = PairingCrypto.sha256(token)
        self.issuedAt = issuedAt
        self.expiresAt = issuedAt &+ ttlSec
    }
}

public struct OutboundPairingSession: Equatable, Sendable {
    public let reqMsgId: Data
    public let peerUserId: Data
    public let peerDisplayName: String
    public let peerEd25519PublicKey: Data
    public let peerX25519PublicKey: Data
    public let peerFingerprint8: String
    public let token: Data
    public let createdAt: UInt32
    public var ackReceivedAt: UInt32?
    public var nonceB: Data?
    public var sasCode: String?
    public var userConfirmed: Bool
    public var lastConfirmSentAt: UInt32?
    public var sentConfirmMsgIds: Set<Data>
}

public struct InboundPairingPrompt: Equatable, Sendable {
    public let reqMsgId: Data
    public let peerUserId: Data
    public let peerDisplayName: String
    public let peerEd25519PublicKey: Data
    public let peerX25519PublicKey: Data
    public let peerFingerprint8: String
    public let token: Data
    public let tokenHash: Data
    public let tokenExpiresAt: UInt32
    public let nonceB: Data
    public let sasCode: String
    public let ackSentAt: UInt32
    public var userConfirmed: Bool
    public var pendingConfirm: LinkUpFrame?
}

public enum PairingDropReason: String, Equatable, Hashable, Sendable {
    case destination = "destination"
    case maxHops = "max_hops"
    case expired = "expired"
    case clockSkew = "clock_skew"
    case badSignature = "bad_signature"
    case usedToken = "used_token"
    case expiredToken = "expired_token"
    case badQRProof = "bad_qr_proof"
    case promptBusy = "prompt_busy"
    case keyMismatch = "key_mismatch"
    case badAckProof = "bad_ack_proof"
    case unknownReq = "unknown_req"
    case badConfirmProof = "bad_confirm_proof"
    case invalidPayload = "payload_len"
}

public enum FriendReqOutcome: Equatable, Sendable {
    case promptAndSendAck(prompt: InboundPairingPrompt, ackFrame: LinkUpFrame)
    case drop(PairingDropReason)

    public var fixtureExpectedString: String {
        switch self {
        case .promptAndSendAck:
            return "deliver"
        case let .drop(reason):
            return "drop:\(reason.rawValue)"
        }
    }
}

public enum FriendAckOutcome: Equatable, Sendable {
    case showSAS(session: OutboundPairingSession)
    case drop(PairingDropReason)

    public var fixtureExpectedString: String {
        switch self {
        case .showSAS:
            return "deliver"
        case let .drop(reason):
            return "drop:\(reason.rawValue)"
        }
    }
}

public enum FriendConfirmOutcome: Equatable, Sendable {
    case heldPendingConfirm
    case completed(peer: PairedPeerResult, receiptFrame: LinkUpFrame)
    case drop(PairingDropReason)

    public var fixtureExpectedString: String {
        switch self {
        case .heldPendingConfirm:
            return "hold:pending_confirm"
        case .completed:
            return "deliver"
        case let .drop(reason):
            return "drop:\(reason.rawValue)"
        }
    }
}

public enum ResponderConfirmOutcome: Equatable, Sendable {
    case waitingForInitiatorConfirm
    case completed(peer: PairedPeerResult, receiptFrame: LinkUpFrame)
    case noActivePrompt
}

public enum ReceiptPairingOutcome: Equatable, Sendable {
    case completed(peer: PairedPeerResult)
    case ignored
}

/// What a fresh scan of a peer's `v=2` QR should do, given any pairing already running with that peer
/// (QR-PAIR-FIX). Local UX policy only: no frame is built, changed or dropped by it.
public enum PairingScanDecision: Equatable, Sendable {
    /// Nothing running with this peer (or the old attempt is dead / was for an older QR): send `FRIEND_REQ`.
    case start
    /// The same QR (same token `t`) was already scanned and that request is still live. A second
    /// `FRIEND_REQ` would replace the session, so the first `FRIEND_ACK` would be dropped as `unknown_req`
    /// while the second request is dropped by the peer as `prompt_busy`: neither phone would ever match.
    case alreadyWaiting
    /// The peer's own request to us is on screen: answering it pairs both ways, a second transcript
    /// would only put a different 6-digit code on each phone.
    case alreadyResponding
}

public enum PairingTimeoutEvent: Equatable, Sendable {
    case outboundAckTimeout(peerDisplayName: String)
    case outboundSASTimeout(peerDisplayName: String)
    case inboundPromptTimeout(peerDisplayName: String)
}

// MARK: - PairingEngine (LOW-2 State Machine)

/// Pure, testable BLE-SPEC v1.3 mutual friend-pairing state machine (`0x05` / `0x06` / `0x07` + SAS).
public final class PairingEngine {
    public static let qrTokenTTLSec: UInt32 = 600
    public static let friendReqTTLSec: UInt16 = 60
    public static let friendAckTTLSec: UInt16 = 30
    public static let friendConfirmTTLSec: UInt16 = 30
    public static let directReceiptTTLSec: UInt16 = 60
    public static let outboundAckTimeoutSec: UInt32 = 30
    public static let sasTimeoutSec: UInt32 = 60
    public static let confirmRetryIntervalSec: UInt32 = 2

    private struct PersistedConsumedTokens: Codable {
        let version: Int
        /// v1: `sha256(t).hexString -> expiresAt`. Still decoded so an older file keeps working.
        let entries: [String: UInt32]
        /// v2: the peer that consumed each token, and whether an unpair released it for that peer only.
        var peers: [String: String]? = nil
        var released: [String]? = nil
    }

    /// PAIR-ONCE-BROKEN (7a355ed6): a consumed token remembers WHICH peer consumed it, so an unpair can
    /// release exactly that peer's entry instead of wiping the cache (which would let a stranger reuse
    /// a token someone else consumed).
    private struct ConsumedToken {
        var expiresAt: UInt32
        var peerUserIdHex: String?
        var releasedForOwner: Bool = false
    }

    public let ownId: Data
    public let deviceKeys: DeviceKeyStore
    public let consumedTokensStorageURL: URL?

    private let nowProvider: () -> UInt32
    private let randomBytesProvider: (Int) -> Data
    private let persistenceQueue = DispatchQueue(
        label: "org.linkup.pairing.token-replay-cache",
        qos: .utility
    )

    public private(set) var activeQRToken: ActiveQRToken?
    public private(set) var outboundSession: OutboundPairingSession?
    public private(set) var activeInboundPrompt: InboundPairingPrompt?

    /// Recently completed inbound session kept for 60 s so retried `FRIEND_CONFIRM`s re-emit `RECEIPT`.
    private var recentlyCompletedInbound: InboundPairingPrompt?

    /// Persisted replay cache of consumed `SHA-256(t)` hashes -> expiry + the peer that spent it.
    private var consumedTokenHashes: [Data: ConsumedToken] = [:]

    public init(
        ownId: Data,
        deviceKeys: DeviceKeyStore,
        consumedTokensStorageURL: URL? = nil,
        initialNow: UInt32? = nil,
        nowProvider: @escaping () -> UInt32 = { UInt32(Date().timeIntervalSince1970) },
        randomBytesProvider: @escaping (Int) -> Data = PairingEngine.defaultRandomBytes
    ) {
        self.ownId = ownId
        self.deviceKeys = deviceKeys
        self.consumedTokensStorageURL = consumedTokensStorageURL
        self.nowProvider = nowProvider
        self.randomBytesProvider = randomBytesProvider

        if let url = consumedTokensStorageURL {
            let (loaded, didModify) = Self.loadConsumedTokens(from: url, now: initialNow)
            self.consumedTokenHashes = loaded
            if didModify {
                let snapshot = loaded
                persistenceQueue.async {
                    Self.writeConsumedTokens(snapshot, to: url)
                }
            }
        }
    }

    deinit {
        if consumedTokensStorageURL != nil {
            persistenceQueue.sync {}
        }
    }

    /// Blocks until any queued atomic token-replay-cache writes finish on disk.
    public func flushPersistence() {
        persistenceQueue.sync {}
    }

    // MARK: - QR Token Management (§7.4)

    /// Generates and activates a fresh 16-byte single-use QR token expiring in 600 s.
    @discardableResult
    public func issueQRToken(now: UInt32? = nil) -> ActiveQRToken {
        let ts = now ?? nowProvider()
        let token = randomBytesProvider(16)
        let active = ActiveQRToken(token: token, issuedAt: ts, ttlSec: Self.qrTokenTTLSec)
        self.activeQRToken = active
        return active
    }

    /// Installs a specific active QR token (useful for deterministic fixture tests).
    public func setActiveQRToken(token: Data, expiresAt: UInt32, issuedAt: UInt32 = 0) {
        self.activeQRToken = ActiveQRToken(
            token: token,
            issuedAt: issuedAt,
            ttlSec: expiresAt >= issuedAt ? (expiresAt - issuedAt) : 0
        )
    }

    /// Marks a token as consumed in the persisted replay cache (survives restarts & friend deletions).
    public func markTokenConsumed(_ token: Data, expiresAt: UInt32, peerUserId: Data? = nil) {
        let hash = PairingCrypto.sha256(token)
        let cacheExpiry = expiresAt &+ UInt32(BLEConstants.clockSkewSec)
        let peerHex = peerUserId?.hexString
        let prev = consumedTokenHashes[hash]
        if let prev {
            if cacheExpiry > prev.expiresAt {
                consumedTokenHashes[hash] = ConsumedToken(expiresAt: cacheExpiry,
                                                          peerUserIdHex: peerHex ?? prev.peerUserIdHex,
                                                          releasedForOwner: prev.releasedForOwner)
            } else if prev.peerUserIdHex == nil, let peerHex {
                // A legacy entry written before the peer binding existed is attributed, not extended,
                // so an already-wedged install recovers without a wipe.
                consumedTokenHashes[hash] = ConsumedToken(expiresAt: prev.expiresAt,
                                                          peerUserIdHex: peerHex,
                                                          releasedForOwner: prev.releasedForOwner)
            }
        } else {
            consumedTokenHashes[hash] = ConsumedToken(expiresAt: cacheExpiry, peerUserIdHex: peerHex)
        }
        if activeQRToken?.tokenHash == hash {
            activeQRToken = nil
        }
        schedulePersistConsumedTokens()
    }

    /// Is this token already spent? `byPeer` is the peer presenting it: a token released by an unpair
    /// is spent for everyone EXCEPT that peer. With no `byPeer` the strict answer is returned.
    public func isTokenConsumed(_ token: Data, now: UInt32? = nil, byPeer: Data? = nil) -> Bool {
        let hash = PairingCrypto.sha256(token)
        guard let entry = consumedTokenHashes[hash] else { return false }
        if entry.releasedForOwner, let byPeer, entry.peerUserIdHex == byPeer.hexString {
            return false
        }
        if let ts = now {
            return ts <= entry.expiresAt
        }
        return true
    }

    /// PAIR-ONCE-BROKEN (7a355ed6): release the consumed-token entries [peerUserId] created, for that
    /// peer only. The entries are KEPT (flagged, not deleted) so the token stays dead for any other
    /// peer who captured the same QR; they still expire with the token.
    @discardableResult
    public func releaseConsumedTokens(forPeer peerUserId: Data) -> Int {
        let peerHex = peerUserId.hexString
        var released = 0
        // Collect first, then mutate: never mutate a Dictionary while iterating it.
        let owned = consumedTokenHashes.filter { $0.value.peerUserIdHex == peerHex && !$0.value.releasedForOwner }
        for (hash, entry) in owned {
            consumedTokenHashes[hash] = ConsumedToken(expiresAt: entry.expiresAt,
                                                      peerUserIdHex: entry.peerUserIdHex,
                                                      releasedForOwner: true)
            released += 1
        }
        if released > 0 { schedulePersistConsumedTokens() }
        return released
    }

    /// PAIR-ONCE-BROKEN (7a355ed6): reset exactly the pairing state scoped to [peerUserId] when that
    /// friend is unpaired, so the same two phones can pair again without wiping the app.
    ///
    /// Released: the consumed-token entries this peer created, and any in-flight request/SAS prompt for
    /// it (an in-flight prompt makes the next FRIEND_REQ fail `promptBusy` with nothing on screen).
    /// Deliberately kept, for security: consumed tokens of every OTHER peer, the device identity keys,
    /// and the §6.1 relay dedup set. The active QR token is NOT rotated -- rotating it would turn the
    /// same-payload re-pair into `badQRProof`.
    @discardableResult
    public func onFriendUnpaired(_ peerUserId: Data) -> Int {
        let released = releaseConsumedTokens(forPeer: peerUserId)
        if let prompt = activeInboundPrompt, prompt.peerUserId == peerUserId {
            activeInboundPrompt = nil
        }
        if let session = outboundSession, session.peerUserId == peerUserId {
            outboundSession = nil
        }
        // A prompt that outlived its deadline wedges EVERY later attempt (promptBusy) whichever peer
        // sends it, so clear a stale one regardless of who it belonged to.
        if let prompt = activeInboundPrompt, nowProvider() > prompt.ackSentAt &+ Self.sasTimeoutSec {
            activeInboundPrompt = nil
        }
        return released
    }

    /// Builds the device's `v=2` pairing QR URI with the active (or newly issued) single-use token.
    public func buildPairV2URI(displayName: String, now: UInt32? = nil) -> String {
        let ts = now ?? nowProvider()
        let token: ActiveQRToken
        if let existing = activeQRToken,
           ts <= existing.expiresAt,
           consumedTokenHashes[existing.tokenHash] == nil {
            token = existing
        } else {
            token = issueQRToken(now: ts)
        }
        return QRPayload.encodePairV2URI(
            userId: ownId,
            displayName: displayName,
            x25519PublicKey: deviceKeys.x25519PublicKeyData,
            ed25519PublicKey: deviceKeys.ed25519PublicKeyData,
            token: token.token
        )
    }

    /// Provides the expected Ed25519 signer public key for `RelayEngine.pairingSignerPublicKeyProvider`.
    public func expectedSignerPublicKey(for frame: LinkUpFrame) -> Data? {
        switch frame.type {
        case .friendReq:
            return frame.friendReqPayload?.senderIk
        case .friendAck:
            guard let session = outboundSession,
                  session.peerUserId == frame.srcId else {
                return nil
            }
            return session.peerEd25519PublicKey
        case .friendConfirm:
            if let prompt = activeInboundPrompt, prompt.peerUserId == frame.srcId {
                return prompt.peerEd25519PublicKey
            }
            if let recent = recentlyCompletedInbound, recent.peerUserId == frame.srcId {
                return recent.peerEd25519PublicKey
            }
            return nil
        default:
            return nil
        }
    }

    // MARK: - Scan Guard & Crossed-Scan Tie-Break (QR-PAIR-FIX)

    /// True while `session` can still lead to a pairing: waiting for `FRIEND_ACK` (30 s from the request)
    /// or inside the 60 s SAS window measured from `FRIEND_ACK`.
    public static func isOutboundLive(_ session: OutboundPairingSession, at ts: UInt32) -> Bool {
        if let ackAt = session.ackReceivedAt {
            return ts <= ackAt &+ sasTimeoutSec
        }
        return ts <= session.createdAt &+ outboundAckTimeoutSec
    }

    /// Crossed scans (both people scanned each other's QR before either request arrived): the transcript
    /// started by the lower `user_id` (unsigned lexicographic, the same order as the SAS salt) is kept on
    /// both phones, so both show the SAME 6-digit code. Deterministic and symmetric: exactly one side wins.
    public static func initiatorWinsCrossedScan(ownId: Data, peerId: Data) -> Bool {
        ownId.lexicographicallyPrecedes(peerId)
    }

    /// See `PairingScanDecision`.
    public func scanDecision(peerUserId: Data, token: Data, now: UInt32? = nil) -> PairingScanDecision {
        let ts = now ?? nowProvider()
        if let prompt = activeInboundPrompt, prompt.peerUserId == peerUserId {
            return .alreadyResponding
        }
        if let session = outboundSession,
           session.peerUserId == peerUserId,
           session.token == token,
           Self.isOutboundLive(session, at: ts) {
            return .alreadyWaiting
        }
        return .start
    }

    // MARK: - Initiator (Phone A): Start Outbound Pairing

    /// Initiates a v1.3 mutual friend request (`0x05`) after scanning B's `v=2` QR payload.
    public func startOutboundPairing(
        scannedV2 payload: QRPayload,
        ownName: String,
        now: UInt32? = nil
    ) throws -> (frame: LinkUpFrame, pending: OutboundPairingSession) {
        guard case let .pairV2(peerId, peerName, peerXpk, peerIk, token) = payload else {
            throw QRPayloadError.invalidURI
        }
        return try startOutboundPairing(
            peerUserId: peerId,
            peerDisplayName: peerName,
            peerX25519PublicKey: peerXpk,
            peerEd25519PublicKey: peerIk,
            token: token,
            ownName: ownName,
            now: now
        )
    }

    public func startOutboundPairing(
        peerUserId: Data,
        peerDisplayName: String,
        peerX25519PublicKey: Data,
        peerEd25519PublicKey: Data,
        token: Data,
        ownName: String,
        now: UInt32? = nil
    ) throws -> (frame: LinkUpFrame, pending: OutboundPairingSession) {
        let ts = now ?? nowProvider()
        let reqMsgId = randomBytesProvider(BLEConstants.msgIdLength)
        let truncatedName = PeerIdentity.truncateDisplayName(ownName)
        let qrProof = PairingCrypto.computeFriendReqProof(
            token: token,
            srcId: ownId,
            senderIk: deviceKeys.ed25519PublicKeyData,
            senderXpk: deviceKeys.x25519PublicKeyData,
            msgId: reqMsgId
        )
        let reqPayload = FriendReqPayload(
            senderIk: deviceKeys.ed25519PublicKeyData,
            senderXpk: deviceKeys.x25519PublicKeyData,
            qrProof: qrProof,
            displayName: truncatedName
        )
        let payloadBytes = try reqPayload.encode()
        let unsignedFrame = LinkUpFrame(
            type: .friendReq,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: reqMsgId,
            createdAt: ts,
            ttlSec: Self.friendReqTTLSec,
            srcId: ownId,
            dstId: peerUserId,
            hopTrace: [],
            payload: payloadBytes,
            signature: nil
        )
        let signature = try deviceKeys.sign(unsignedFrame.signedBytes())
        let signedFrame = LinkUpFrame(
            type: .friendReq,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: reqMsgId,
            createdAt: ts,
            ttlSec: Self.friendReqTTLSec,
            srcId: ownId,
            dstId: peerUserId,
            hopTrace: [],
            payload: payloadBytes,
            signature: signature
        )

        let session = OutboundPairingSession(
            reqMsgId: reqMsgId,
            peerUserId: peerUserId,
            peerDisplayName: peerDisplayName,
            peerEd25519PublicKey: peerEd25519PublicKey,
            peerX25519PublicKey: peerX25519PublicKey,
            peerFingerprint8: PairingCrypto.ed25519FingerprintHex(peerEd25519PublicKey),
            token: token,
            createdAt: ts,
            ackReceivedAt: nil,
            nonceB: nil,
            sasCode: nil,
            userConfirmed: false,
            lastConfirmSentAt: nil,
            sentConfirmMsgIds: []
        )
        self.outboundSession = session
        return (frame: signedFrame, pending: session)
    }

    // MARK: - Responder (Phone B): Receive FRIEND_REQ (0x05)

    /// Validates an incoming `FRIEND_REQ` (`0x05`) and, if valid, opens B's SAS prompt and returns
    /// the signed `FRIEND_ACK` (`0x06`) to send back directly to A.
    public func handleIncomingFriendReq(
        _ frame: LinkUpFrame,
        existingFriendKeys: (ik: Data?, xpk: Data?)? = nil,
        now: UInt32? = nil
    ) -> FriendReqOutcome {
        let ts = now ?? nowProvider()

        guard frame.type == .friendReq else {
            return .drop(.invalidPayload)
        }
        guard frame.maxHops == 0, frame.hopCount == 0 else {
            return .drop(.maxHops)
        }
        guard frame.dstId == ownId else {
            return .drop(.destination)
        }
        if UInt64(ts) > frame.expiresAt {
            return .drop(.expired)
        }
        if UInt64(frame.createdAt) > UInt64(ts) + BLEConstants.clockSkewSec {
            return .drop(.clockSkew)
        }
        guard let payload = frame.friendReqPayload else {
            return .drop(.invalidPayload)
        }
        guard PairingCrypto.verifyEd25519Signature(frame: frame, publicKeyData: payload.senderIk) else {
            return .drop(.badSignature)
        }

        // Rate limit: 1 active pairing prompt at a time (§7.4)
        if activeInboundPrompt != nil {
            return .drop(.promptBusy)
        }

        // Existing friend protection: reject different ik/xpk; allow nil/nil legacy v1 upgrade via SAS
        if let existing = existingFriendKeys {
            if let existingIk = existing.ik, existingIk != payload.senderIk {
                return .drop(.keyMismatch)
            }
            if let existingXpk = existing.xpk, existingXpk != payload.senderXpk {
                return .drop(.keyMismatch)
            }
        }

        // Validate active single-use QR token t
        guard let activeToken = activeQRToken else {
            return .drop(.expiredToken)
        }
        if isTokenConsumed(activeToken.token, now: ts, byPeer: frame.srcId) {
            return .drop(.usedToken)
        }
        if ts > activeToken.expiresAt {
            return .drop(.expiredToken)
        }

        let expectedProof = PairingCrypto.computeFriendReqProof(
            token: activeToken.token,
            srcId: frame.srcId,
            senderIk: payload.senderIk,
            senderXpk: payload.senderXpk,
            msgId: frame.msgId
        )
        guard PairingCrypto.constantTimeEquals(expectedProof, payload.qrProof) else {
            return .drop(.badQRProof)
        }

        // QR-PAIR-FIX crossed scans: we also sent this peer a FRIEND_REQ (both people scanned). Answering
        // both would leave each phone showing the code of a DIFFERENT transcript, so the codes never match.
        // Keep one transcript on both phones: ours if the peer already answered it or we have the lower
        // user_id (drop theirs as prompt_busy, the token stays unused); otherwise answer theirs and retire
        // ours (the caller also purges our queued FRIEND_REQ).
        var retiresOutboundSession = false
        if let outbound = outboundSession,
           outbound.peerUserId == frame.srcId,
           Self.isOutboundLive(outbound, at: ts) {
            if outbound.nonceB != nil || Self.initiatorWinsCrossedScan(ownId: ownId, peerId: frame.srcId) {
                return .drop(.promptBusy)
            }
            retiresOutboundSession = true
        }

        // Valid FRIEND_REQ: generate nonce_B, build signed FRIEND_ACK, derive 6-digit SAS
        let nonceB = randomBytesProvider(16)
        let ackMsgId = randomBytesProvider(BLEConstants.msgIdLength)
        let ackProof = PairingCrypto.computeFriendAckProof(
            token: activeToken.token,
            srcId: ownId,
            dstId: frame.srcId,
            reqMsgId: frame.msgId,
            nonceB: nonceB,
            ackMsgId: ackMsgId
        )
        let ackPayload = FriendAckPayload(reqMsgId: frame.msgId, nonceB: nonceB, ackProof: ackProof)
        guard let ackPayloadBytes = try? ackPayload.encode() else {
            return .drop(.invalidPayload)
        }
        let unsignedAck = LinkUpFrame(
            type: .friendAck,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: ackMsgId,
            createdAt: ts,
            ttlSec: Self.friendAckTTLSec,
            srcId: ownId,
            dstId: frame.srcId,
            hopTrace: [],
            payload: ackPayloadBytes,
            signature: nil
        )
        guard let ackSignature = try? deviceKeys.sign(unsignedAck.signedBytes()) else {
            return .drop(.badSignature)
        }
        let ackFrame = LinkUpFrame(
            type: .friendAck,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: ackMsgId,
            createdAt: ts,
            ttlSec: Self.friendAckTTLSec,
            srcId: ownId,
            dstId: frame.srcId,
            hopTrace: [],
            payload: ackPayloadBytes,
            signature: ackSignature
        )

        let sasCode = PairingCrypto.deriveSAS(
            token: activeToken.token,
            idA: frame.srcId,
            idB: ownId,
            ikA: payload.senderIk,
            ikB: deviceKeys.ed25519PublicKeyData,
            xpkA: payload.senderXpk,
            xpkB: deviceKeys.x25519PublicKeyData,
            nonceB: nonceB
        )
        let prompt = InboundPairingPrompt(
            reqMsgId: frame.msgId,
            peerUserId: frame.srcId,
            peerDisplayName: payload.displayName,
            peerEd25519PublicKey: payload.senderIk,
            peerX25519PublicKey: payload.senderXpk,
            peerFingerprint8: PairingCrypto.ed25519FingerprintHex(payload.senderIk),
            token: activeToken.token,
            tokenHash: activeToken.tokenHash,
            tokenExpiresAt: activeToken.expiresAt,
            nonceB: nonceB,
            sasCode: sasCode,
            ackSentAt: ts,
            userConfirmed: false,
            pendingConfirm: nil
        )
        self.activeInboundPrompt = prompt
        if retiresOutboundSession {
            self.outboundSession = nil
        }
        return .promptAndSendAck(prompt: prompt, ackFrame: ackFrame)
    }

    // MARK: - Initiator (Phone A): Receive FRIEND_ACK (0x06)

    /// Verifies B's `FRIEND_ACK` (`0x06`) against the scanned QR's `B.ik` and `t`, derives the 6-digit SAS,
    /// and starts A's 60 s SAS verification window.
    public func handleIncomingFriendAck(
        _ frame: LinkUpFrame,
        now: UInt32? = nil
    ) -> FriendAckOutcome {
        let ts = now ?? nowProvider()

        guard frame.type == .friendAck else {
            return .drop(.invalidPayload)
        }
        guard frame.maxHops == 0, frame.hopCount == 0 else {
            return .drop(.maxHops)
        }
        guard frame.dstId == ownId else {
            return .drop(.destination)
        }
        if UInt64(ts) > frame.expiresAt {
            return .drop(.expired)
        }
        if UInt64(frame.createdAt) > UInt64(ts) + BLEConstants.clockSkewSec {
            return .drop(.clockSkew)
        }
        guard let payload = frame.friendAckPayload else {
            return .drop(.invalidPayload)
        }
        guard var session = outboundSession,
              session.peerUserId == frame.srcId,
              session.reqMsgId == payload.reqMsgId else {
            return .drop(.unknownReq)
        }
        guard PairingCrypto.verifyEd25519Signature(frame: frame, publicKeyData: session.peerEd25519PublicKey) else {
            return .drop(.badSignature)
        }

        let expectedAckProof = PairingCrypto.computeFriendAckProof(
            token: session.token,
            srcId: frame.srcId,
            dstId: ownId,
            reqMsgId: payload.reqMsgId,
            nonceB: payload.nonceB,
            ackMsgId: frame.msgId
        )
        guard PairingCrypto.constantTimeEquals(expectedAckProof, payload.ackProof) else {
            return .drop(.badAckProof)
        }

        let sasCode = PairingCrypto.deriveSAS(
            token: session.token,
            idA: ownId,
            idB: session.peerUserId,
            ikA: deviceKeys.ed25519PublicKeyData,
            ikB: session.peerEd25519PublicKey,
            xpkA: deviceKeys.x25519PublicKeyData,
            xpkB: session.peerX25519PublicKey,
            nonceB: payload.nonceB
        )
        session.ackReceivedAt = ts
        session.nonceB = payload.nonceB
        session.sasCode = sasCode
        self.outboundSession = session
        return .showSAS(session: session)
    }

    // MARK: - Initiator (Phone A): Confirm SAS & Retry FRIEND_CONFIRM (0x07)

    /// Called when A's user visually verifies the 6-digit SAS and taps Confirm.
    /// Marks A as `"Pending"` (does NOT persist B yet) and builds the signed `FRIEND_CONFIRM` (`0x07`).
    public func confirmOnInitiator(now: UInt32? = nil) throws -> LinkUpFrame? {
        let ts = now ?? nowProvider()
        guard var session = outboundSession,
              let nonceB = session.nonceB else {
            return nil
        }
        session.userConfirmed = true
        let frame = try buildFriendConfirmFrame(session: &session, nonceB: nonceB, now: ts)
        self.outboundSession = session
        return frame
    }

    /// Cancels A's active outbound pairing session (e.g. user tapped Decline on SAS mismatch).
    public func cancelOutboundPairing() {
        outboundSession = nil
    }

    /// Re-builds a fresh `FRIEND_CONFIRM` (`0x07`, new `msg_id` + `confirm_proof` + signature) every 2 s
    /// while A is waiting for B's direct `RECEIPT` (`0x02`).
    public func buildRetryConfirmIfDue(now: UInt32? = nil) throws -> LinkUpFrame? {
        let ts = now ?? nowProvider()
        guard var session = outboundSession,
              session.userConfirmed,
              let nonceB = session.nonceB,
              let ackAt = session.ackReceivedAt,
              ts <= ackAt &+ Self.sasTimeoutSec else {
            return nil
        }
        if let lastSent = session.lastConfirmSentAt,
           ts < lastSent &+ Self.confirmRetryIntervalSec {
            return nil
        }
        let frame = try buildFriendConfirmFrame(session: &session, nonceB: nonceB, now: ts)
        self.outboundSession = session
        return frame
    }

    private func buildFriendConfirmFrame(
        session: inout OutboundPairingSession,
        nonceB: Data,
        now: UInt32
    ) throws -> LinkUpFrame {
        let confirmMsgId = randomBytesProvider(BLEConstants.msgIdLength)
        let confirmProof = PairingCrypto.computeFriendConfirmProof(
            token: session.token,
            srcId: ownId,
            dstId: session.peerUserId,
            reqMsgId: session.reqMsgId,
            nonceB: nonceB,
            confirmMsgId: confirmMsgId
        )
        let confirmPayload = FriendConfirmPayload(reqMsgId: session.reqMsgId, confirmProof: confirmProof)
        let payloadBytes = try confirmPayload.encode()
        let unsignedFrame = LinkUpFrame(
            type: .friendConfirm,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: confirmMsgId,
            createdAt: now,
            ttlSec: Self.friendConfirmTTLSec,
            srcId: ownId,
            dstId: session.peerUserId,
            hopTrace: [],
            payload: payloadBytes,
            signature: nil
        )
        let signature = try deviceKeys.sign(unsignedFrame.signedBytes())
        let signedFrame = LinkUpFrame(
            type: .friendConfirm,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: confirmMsgId,
            createdAt: now,
            ttlSec: Self.friendConfirmTTLSec,
            srcId: ownId,
            dstId: session.peerUserId,
            hopTrace: [],
            payload: payloadBytes,
            signature: signature
        )
        session.lastConfirmSentAt = now
        session.sentConfirmMsgIds.insert(confirmMsgId)
        return signedFrame
    }

    // MARK: - Responder (Phone B): Receive FRIEND_CONFIRM (0x07) & Confirm/Decline

    /// Handles an incoming `FRIEND_CONFIRM` (`0x07`) on B.
    /// - If B's user has NOT confirmed yet, holds it in `pendingConfirm` (`.heldPendingConfirm`, NEVER drops).
    /// - If B's user already confirmed (or recently completed within 60 s), completes pairing and returns
    ///   a direct `RECEIPT` (`0x02`, `max_hops = 0`) acknowledging `frame.msgId`.
    public func handleIncomingFriendConfirm(
        _ frame: LinkUpFrame,
        now: UInt32? = nil
    ) -> FriendConfirmOutcome {
        let ts = now ?? nowProvider()

        guard frame.type == .friendConfirm else {
            return .drop(.invalidPayload)
        }
        guard frame.maxHops == 0, frame.hopCount == 0 else {
            return .drop(.maxHops)
        }
        guard frame.dstId == ownId else {
            return .drop(.destination)
        }
        if UInt64(ts) > frame.expiresAt {
            return .drop(.expired)
        }
        if UInt64(frame.createdAt) > UInt64(ts) + BLEConstants.clockSkewSec {
            return .drop(.clockSkew)
        }
        guard let payload = frame.friendConfirmPayload else {
            return .drop(.invalidPayload)
        }

        // Check active prompt first, then recently completed within 60 s retry window
        let targetPrompt: InboundPairingPrompt
        let isRetryAfterCompletion: Bool
        if let active = activeInboundPrompt,
           active.reqMsgId == payload.reqMsgId,
           active.peerUserId == frame.srcId {
            targetPrompt = active
            isRetryAfterCompletion = false
        } else if let recent = recentlyCompletedInbound,
                  ts <= recent.ackSentAt &+ Self.sasTimeoutSec,
                  recent.reqMsgId == payload.reqMsgId,
                  recent.peerUserId == frame.srcId {
            targetPrompt = recent
            isRetryAfterCompletion = true
        } else {
            return .drop(.unknownReq)
        }

        guard PairingCrypto.verifyEd25519Signature(frame: frame, publicKeyData: targetPrompt.peerEd25519PublicKey) else {
            return .drop(.badSignature)
        }

        let expectedConfirmProof = PairingCrypto.computeFriendConfirmProof(
            token: targetPrompt.token,
            srcId: frame.srcId,
            dstId: ownId,
            reqMsgId: payload.reqMsgId,
            nonceB: targetPrompt.nonceB,
            confirmMsgId: frame.msgId
        )
        guard PairingCrypto.constantTimeEquals(expectedConfirmProof, payload.confirmProof) else {
            return .drop(.badConfirmProof)
        }

        if isRetryAfterCompletion {
            let receipt = buildDirectReceipt(to: frame.srcId, ackedMsgId: frame.msgId, now: ts)
            let peer = PairedPeerResult(
                userId: targetPrompt.peerUserId,
                displayName: targetPrompt.peerDisplayName,
                ed25519PublicKey: targetPrompt.peerEd25519PublicKey,
                x25519PublicKey: targetPrompt.peerX25519PublicKey
            )
            return .completed(peer: peer, receiptFrame: receipt)
        }

        // Out-of-order confirm: hold in pendingConfirm until B's user taps Confirm
        if !targetPrompt.userConfirmed {
            var updated = targetPrompt
            updated.pendingConfirm = frame
            self.activeInboundPrompt = updated
            return .heldPendingConfirm
        }

        // Both confirmed: finalize B, consume token t, emit direct RECEIPT
        return finalizeInboundPrompt(targetPrompt, confirmFrame: frame, now: ts)
    }

    /// Called when B's user taps Confirm on the SAS prompt.
    /// Marks B confirmed, consumes token `t`, and if `pendingConfirm` was already held, immediately
    /// completes pairing and emits the direct `RECEIPT` (`0x02`, `max_hops = 0`).
    public func confirmOnResponder(now: UInt32? = nil) -> ResponderConfirmOutcome {
        let ts = now ?? nowProvider()
        guard var prompt = activeInboundPrompt else {
            return .noActivePrompt
        }
        prompt.userConfirmed = true
        markTokenConsumed(prompt.token, expiresAt: prompt.tokenExpiresAt, peerUserId: prompt.peerUserId)

        if let heldConfirm = prompt.pendingConfirm {
            if case let .completed(peer, receipt) = finalizeInboundPrompt(prompt, confirmFrame: heldConfirm, now: ts) {
                return .completed(peer: peer, receiptFrame: receipt)
            }
        }

        self.activeInboundPrompt = prompt
        return .waitingForInitiatorConfirm
    }

    /// Called when B's user taps Decline on the SAS prompt. Consumes token `t` and clears state.
    public func declineOnResponder(now: UInt32? = nil) {
        guard let prompt = activeInboundPrompt else { return }
        markTokenConsumed(prompt.token, expiresAt: prompt.tokenExpiresAt, peerUserId: prompt.peerUserId)
        activeInboundPrompt = nil
    }

    // MARK: - Initiator (Phone A): Receive Direct RECEIPT (0x02)

    /// Completes A's pairing when B's direct `RECEIPT` (`0x02`) acknowledges any of A's sent `FRIEND_CONFIRM` `msg_id`s.
    public func handleIncomingReceipt(_ frame: LinkUpFrame) -> ReceiptPairingOutcome {
        guard frame.type == .receipt,
              frame.dstId == ownId,
              let ackedMsgId = frame.receiptAcknowledgedMsgId,
              let session = outboundSession,
              session.userConfirmed,
              session.peerUserId == frame.srcId,
              session.sentConfirmMsgIds.contains(ackedMsgId) else {
            return .ignored
        }

        let peer = PairedPeerResult(
            userId: session.peerUserId,
            displayName: session.peerDisplayName,
            ed25519PublicKey: session.peerEd25519PublicKey,
            x25519PublicKey: session.peerX25519PublicKey
        )
        self.outboundSession = nil
        return .completed(peer: peer)
    }

    // MARK: - Timeout Ticker (§5.3, §7.4)

    /// Evaluates 30 s `FRIEND_ACK` wait timeout and 60 s SAS timeouts on both sides, consuming `t` on B's timeout.
    @discardableResult
    public func tickTimeouts(now: UInt32? = nil) -> [PairingTimeoutEvent] {
        let ts = now ?? nowProvider()
        var events = [PairingTimeoutEvent]()

        // Outbound timeouts on A
        if let session = outboundSession {
            if let ackAt = session.ackReceivedAt {
                if ts > ackAt &+ Self.sasTimeoutSec {
                    events.append(.outboundSASTimeout(peerDisplayName: session.peerDisplayName))
                    outboundSession = nil
                }
            } else if ts > session.createdAt &+ Self.outboundAckTimeoutSec {
                events.append(.outboundAckTimeout(peerDisplayName: session.peerDisplayName))
                outboundSession = nil
            }
        }

        // Inbound 60 s timeout from FRIEND_ACK on B
        if let prompt = activeInboundPrompt, ts > prompt.ackSentAt &+ Self.sasTimeoutSec {
            markTokenConsumed(prompt.token, expiresAt: prompt.tokenExpiresAt, peerUserId: prompt.peerUserId)
            events.append(.inboundPromptTimeout(peerDisplayName: prompt.peerDisplayName))
            activeInboundPrompt = nil
        }

        // Expire recentlyCompletedInbound after 60 s
        if let recent = recentlyCompletedInbound, ts > recent.ackSentAt &+ Self.sasTimeoutSec {
            recentlyCompletedInbound = nil
        }

        // Prune expired consumed token hashes
        let beforeCount = consumedTokenHashes.count
        consumedTokenHashes = consumedTokenHashes.filter { ts <= $0.value.expiresAt }
        if consumedTokenHashes.count != beforeCount {
            schedulePersistConsumedTokens()
        }

        return events
    }

    // MARK: - Private Helpers

    private func finalizeInboundPrompt(
        _ prompt: InboundPairingPrompt,
        confirmFrame: LinkUpFrame,
        now: UInt32
    ) -> FriendConfirmOutcome {
        markTokenConsumed(prompt.token, expiresAt: prompt.tokenExpiresAt, peerUserId: prompt.peerUserId)
        let receipt = buildDirectReceipt(to: prompt.peerUserId, ackedMsgId: confirmFrame.msgId, now: now)
        let peer = PairedPeerResult(
            userId: prompt.peerUserId,
            displayName: prompt.peerDisplayName,
            ed25519PublicKey: prompt.peerEd25519PublicKey,
            x25519PublicKey: prompt.peerX25519PublicKey
        )
        recentlyCompletedInbound = prompt
        activeInboundPrompt = nil
        return .completed(peer: peer, receiptFrame: receipt)
    }

    private func buildDirectReceipt(to dstId: Data, ackedMsgId: Data, now: UInt32) -> LinkUpFrame {
        LinkUpFrame(
            type: .receipt,
            flags: [],
            hopCount: 0,
            maxHops: 0,
            msgId: randomBytesProvider(BLEConstants.msgIdLength),
            createdAt: now,
            ttlSec: Self.directReceiptTTLSec,
            srcId: ownId,
            dstId: dstId,
            hopTrace: [],
            payload: ackedMsgId,
            signature: nil
        )
    }

    private func schedulePersistConsumedTokens() {
        guard let url = consumedTokensStorageURL else { return }
        let snapshot = consumedTokenHashes
        persistenceQueue.async {
            Self.writeConsumedTokens(snapshot, to: url)
        }
    }

    private static func loadConsumedTokens(
        from url: URL,
        now: UInt32?
    ) -> (entries: [Data: ConsumedToken], didModify: Bool) {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(PersistedConsumedTokens.self, from: data),
              snapshot.version == 1 || snapshot.version == 2 else {
            return ([:], false)
        }
        var loaded = [Data: ConsumedToken]()
        var didModify = false
        // A v1 file has no peer binding and no released flag: those entries stay strict (spent for
        // everyone) until the token expires, which is the safe default.
        let releasedSet = Set(snapshot.released ?? [])
        for (hexHash, expiry) in snapshot.entries {
            guard let hash = Data(hexString: hexHash), hash.count == 32 else {
                didModify = true
                continue
            }
            if let now, now > expiry {
                didModify = true
                continue
            }
            loaded[hash] = ConsumedToken(
                expiresAt: expiry,
                peerUserIdHex: snapshot.peers?[hexHash],
                releasedForOwner: releasedSet.contains(hexHash)
            )
        }
        return (loaded, didModify)
    }

    private static func writeConsumedTokens(_ snapshot: [Data: ConsumedToken], to url: URL) {
        var hexEntries = [String: UInt32]()
        var peers = [String: String]()
        var released = [String]()
        for (hash, entry) in snapshot {
            let hex = hash.hexString
            hexEntries[hex] = entry.expiresAt
            if let peer = entry.peerUserIdHex { peers[hex] = peer }
            if entry.releasedForOwner { released.append(hex) }
        }
        let payload = PersistedConsumedTokens(version: 2, entries: hexEntries,
                                              peers: peers.isEmpty ? nil : peers,
                                              released: released.isEmpty ? nil : released)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    public static func defaultRandomBytes(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
        }
        return Data(bytes)
    }
}
