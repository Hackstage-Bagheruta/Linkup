import CryptoKit
import Foundation

// LOW-6 (1837bea6): BCAST kinds REPORT 0x03 / VOTE 0x04 / RESOLVE 0x05 (BLE-SPEC v1.4, docs/spec/LOW-6.md §2).
// Mirrors decodeFrame / build*Frame in core/reports/report.mjs; reasons are the vector `reason` strings.

public enum IssueReportDecodeError: String, Error, Equatable, Sendable {
    case length
    case notBcast = "not_bcast"
    case dstId = "dst_id"
    case srcIdReserved = "src_id_reserved"
    case payloadLen = "payload_len"
    case unknownKind = "unknown_kind"
    case payloadVersion = "payload_version"
    case unknownKey = "unknown_key"
    case srcId = "src_id"
    case signature
    case keyId = "key_id"
    case category
    case outOfBounds = "out_of_bounds"
    case ttl
    case voteValue = "vote_value"
}

/// A verified REPORT / VOTE / RESOLVE.
public struct IssueReportEvent: Equatable, Hashable, Sendable {
    public enum Body: Equatable, Hashable, Sendable {
        case report(category: UInt8, latE6: Int32, lonE6: Int32)
        case vote(yes: Bool, reportId: Data)
        case resolve(keyId: UInt8, reportId: Data)
    }

    public let msgId: Data
    public let createdAt: UInt32
    public let ttlSec: UInt16
    public let srcId: Data
    public let hopCount: UInt8
    public let body: Body

    public init(msgId: Data, createdAt: UInt32, ttlSec: UInt16, srcId: Data, hopCount: UInt8, body: Body) {
        self.msgId = msgId
        self.createdAt = createdAt
        self.ttlSec = ttlSec
        self.srcId = srcId
        self.hopCount = hopCount
        self.body = body
    }
}

public enum IssueReportCodec {
    // MARK: - Decode + verify (§2.3, §2.4)

    /// Full decode of a raw frame (SPEC §5 validation first, then the LOW-6 rules). Used by the vectors,
    /// the server-sync mock and frames returned by a sync service.
    public static func decode(rawFrame: Data, keyStore: OrganizerKeyStore) -> Result<IssueReportEvent, IssueReportDecodeError> {
        let frame: LinkUpFrame
        do {
            frame = try LinkUpFrame.decode(rawFrame)
        } catch let error as FrameValidationError {
            return .failure(map(error))
        } catch {
            return .failure(.length)
        }
        return decode(frame: frame, keyStore: keyStore)
    }

    /// LOW-6 checks on a frame that already passed SPEC §5 validation. Order as in `decodeFrame`.
    public static func decode(frame: LinkUpFrame, keyStore: OrganizerKeyStore) -> Result<IssueReportEvent, IssueReportDecodeError> {
        guard frame.type == .bcast else { return .failure(.notBcast) }
        guard frame.dstId == BLEConstants.broadcastId else { return .failure(.dstId) }
        guard frame.srcId != BLEConstants.zeroId, frame.srcId != BLEConstants.broadcastId else {
            return .failure(.srcIdReserved)
        }
        let payload = [UInt8](frame.payload)
        guard payload.count >= 3 else { return .failure(.payloadLen) }
        let keyId = payload[0]
        guard let kind = BroadcastKind(rawValue: payload[1]), kind.isIssueReportKind else {
            return .failure(.unknownKind)
        }
        // REPORT/VOTE key_id before ver (as Android): a key_id/kind mismatch is a `broadcast_kind` drop
        // whatever follows, e.g. the v1 fixture `unknown_broadcast_kind` (key_id 1, kind 0x03, 1-byte body).
        // Same vector results as the reference order (no vector has both a bad key_id and a bad ver).
        if kind != .issueResolve, keyId != IssueReportRules.selfSignedKeyId { return .failure(.keyId) }
        guard payload[2] == IssueReportRules.payloadVersion else { return .failure(.payloadVersion) }
        guard let signature = frame.signature, signature.count == BLEConstants.signatureSize else {
            return .failure(.signature)
        }

        if kind == .issueResolve {
            guard payload.count == IssueReportRules.resolvePayloadLen else { return .failure(.payloadLen) }
            guard keyId != IssueReportRules.selfSignedKeyId, let orgKey = keyStore.key(for: keyId) else {
                return .failure(.unknownKey)
            }
            guard frame.srcId == orgKey.expectedSourceId else { return .failure(.srcId) }
            guard verify(publicKey: orgKey.publicKey, signature: signature, frame: frame) else {
                return .failure(.signature)
            }
            return .success(event(frame, .resolve(keyId: keyId, reportId: Data(payload[3..<11]))))
        }

        // REPORT / VOTE: self-signed by the anonymous key carried in the payload (key_id 0 checked above).
        let expectedLen = kind == .issueReport ? IssueReportRules.reportPayloadLen : IssueReportRules.votePayloadLen
        guard payload.count == expectedLen else { return .failure(.payloadLen) }
        let publicKey = Data(payload[12..<44])
        guard sourceId(for: publicKey) == frame.srcId else { return .failure(.srcId) }
        guard verify(publicKey: publicKey, signature: signature, frame: frame) else {
            return .failure(.signature)
        }

        if kind == .issueReport {
            guard let category = IssueReportCategory.category(code: payload[3]) else { return .failure(.category) }
            let latE6 = readInt32BE(payload, at: 4)
            let lonE6 = readInt32BE(payload, at: 8)
            guard IssueReportRules.inBounds(latE6: latE6, lonE6: lonE6) else { return .failure(.outOfBounds) }
            guard frame.ttlSec == category.ttlSec else { return .failure(.ttl) }
            return .success(event(frame, .report(category: category.code, latE6: latE6, lonE6: lonE6)))
        }
        guard payload[3] <= 1 else { return .failure(.voteValue) }
        guard frame.ttlSec <= IssueReportRules.maxVoteTtlSec else { return .failure(.ttl) }
        return .success(event(frame, .vote(yes: payload[3] == 1, reportId: Data(payload[4..<12]))))
    }

    /// §6.1 drop reason for the relay pipeline / LOG v1, aligned with Android LOW-6c (6373650):
    /// REPORT/VOTE with key_id ≠ 0 or an unknown kind → `broadcast_kind` (so the v1 fixture
    /// `unknown_broadcast_kind`, key_id 1 + kind 0x03, keeps its result); bad length / ver / category /
    /// position / vote value → `payload_len`; wrong TTL → `ttl`; src_id ≠ SHA-256(pk) → `organizer_source`.
    public static func dropReason(for error: IssueReportDecodeError) -> DropReason {
        switch error {
        case .signature:
            return .badSignature
        case .unknownKey:
            return .unknownKey
        case .srcId:
            return .organizerSource
        case .srcIdReserved:
            return .source
        case .dstId:
            return .destination
        case .length:
            return .lengthMismatch
        case .notBcast:
            return .type
        case .unknownKind, .keyId:
            return .broadcastKind
        case .payloadLen, .payloadVersion, .category, .outOfBounds, .voteValue:
            return .payloadLen
        case .ttl:
            return .ttl
        }
    }

    // MARK: - Build + sign (§2.1, §2.2)

    public static func reportPayload(category: UInt8, latE6: Int32, lonE6: Int32, reporterPublicKey: Data) -> Data {
        var p = Data([IssueReportRules.selfSignedKeyId, BroadcastKind.issueReport.rawValue, IssueReportRules.payloadVersion, category])
        appendInt32BE(latE6, to: &p)
        appendInt32BE(lonE6, to: &p)
        p.append(reporterPublicKey)
        return p
    }

    public static func votePayload(yes: Bool, reportId: Data, voterPublicKey: Data) -> Data {
        var p = Data([IssueReportRules.selfSignedKeyId, BroadcastKind.issueVote.rawValue, IssueReportRules.payloadVersion, yes ? 1 : 0])
        p.append(reportId)
        p.append(voterPublicKey)
        return p
    }

    public static func resolvePayload(keyId: UInt8, reportId: Data) -> Data {
        var p = Data([keyId, BroadcastKind.issueResolve.rawValue, IssueReportRules.payloadVersion])
        p.append(reportId)
        return p
    }

    /// REPORT at the phone's own position; `ttl_sec` is exactly the category TTL.
    public static func makeReportFrame(
        category: IssueReportCategory,
        latE6: Int32,
        lonE6: Int32,
        createdAt: UInt32,
        msgId: Data = randomMsgId(),
        key: Curve25519.Signing.PrivateKey
    ) throws -> LinkUpFrame {
        let pk = key.publicKey.rawRepresentation
        let payload = reportPayload(category: category.code, latE6: latE6, lonE6: lonE6, reporterPublicKey: pk)
        return try signed(payload: payload, msgId: msgId, createdAt: createdAt, ttlSec: category.ttlSec,
                          srcId: sourceId(for: pk)) { try key.signature(for: $0) }
    }

    public static func makeVoteFrame(
        yes: Bool,
        reportId: Data,
        ttlSec: UInt16,
        createdAt: UInt32,
        msgId: Data = randomMsgId(),
        key: Curve25519.Signing.PrivateKey
    ) throws -> LinkUpFrame {
        let pk = key.publicKey.rawRepresentation
        let payload = votePayload(yes: yes, reportId: reportId, voterPublicKey: pk)
        return try signed(payload: payload, msgId: msgId, createdAt: createdAt, ttlSec: ttlSec,
                          srcId: sourceId(for: pk)) { try key.signature(for: $0) }
    }

    /// RESOLVE signed with an unlocked organizer key (LOW-5) that is in the trusted key table.
    public static func makeResolveFrame(
        reportId: Data,
        createdAt: UInt32,
        msgId: Data = randomMsgId(),
        signingKey: UnlockedOrganizerSigningKey,
        keyStore: OrganizerKeyStore
    ) throws -> LinkUpFrame {
        guard let trusted = keyStore.key(for: signingKey.keyId), trusted.publicKey == signingKey.publicKey else {
            throw OrganizerComposeError.untrustedSigningKey
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: signingKey.seed32)
        let payload = resolvePayload(keyId: signingKey.keyId, reportId: reportId)
        return try signed(payload: payload, msgId: msgId, createdAt: createdAt, ttlSec: IssueReportRules.resolveTtlSec,
                          srcId: trusted.expectedSourceId) { try key.signature(for: $0) }
    }

    /// src_id rule (SPEC §7.1): first 8 bytes of SHA-256(public key).
    public static func sourceId(for publicKey: Data) -> Data {
        Data(SHA256.hash(data: publicKey).prefix(BLEConstants.userIdLength))
    }

    public static func randomMsgId() -> Data {
        var bytes = [UInt8](repeating: 0, count: BLEConstants.msgIdLength)
        repeat {
            if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
                for idx in bytes.indices { bytes[idx] = UInt8.random(in: 0...255) }
            }
        } while bytes.allSatisfy { $0 == 0 }
        return Data(bytes)
    }

    // MARK: - Helpers

    private static func signed(
        payload: Data,
        msgId: Data,
        createdAt: UInt32,
        ttlSec: UInt16,
        srcId: Data,
        sign: (Data) throws -> Data
    ) throws -> LinkUpFrame {
        func frame(_ signature: Data?) -> LinkUpFrame {
            LinkUpFrame(
                type: .bcast,
                flags: [],
                hopCount: 0,
                maxHops: BLEConstants.defaultMaxHops,
                msgId: msgId,
                createdAt: createdAt,
                ttlSec: ttlSec,
                srcId: srcId,
                dstId: BLEConstants.broadcastId,
                hopTrace: [],
                payload: payload,
                signature: signature
            )
        }
        let signature = try sign(frame(nil).signedBytes())
        let result = frame(signature)
        _ = try result.encode()
        return result
    }

    private static func event(_ frame: LinkUpFrame, _ body: IssueReportEvent.Body) -> IssueReportEvent {
        IssueReportEvent(msgId: frame.msgId, createdAt: frame.createdAt, ttlSec: frame.ttlSec,
                         srcId: frame.srcId, hopCount: frame.hopCount, body: body)
    }

    private static func verify(publicKey: Data, signature: Data, frame: LinkUpFrame) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: frame.signedBytes())
    }

    private static func map(_ error: FrameValidationError) -> IssueReportDecodeError {
        switch error {
        case .oversized, .truncatedHeader, .lengthMismatch, .invalidFieldLength, .maxHopsExceeded,
             .hopCountExceedsMaxHops, .cannotRelay:
            return .length
        case .unknownVersion, .unknownType:
            return .notBcast
        case .invalidTTL:
            return .ttl
        case .invalidSource:
            return .srcIdReserved
        case .invalidDestination:
            return .dstId
        case .invalidPayloadLength, .invalidBroadcastBody, .invalidUTF8Payload:
            return .payloadLen
        case .unknownBroadcastKind:
            return .unknownKind
        }
    }

    private static func readInt32BE(_ bytes: [UInt8], at offset: Int) -> Int32 {
        let u = (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        return Int32(bitPattern: u)
    }

    private static func appendInt32BE(_ value: Int32, to data: inout Data) {
        let u = UInt32(bitPattern: value)
        data.append(contentsOf: [UInt8(u >> 24 & 0xFF), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)])
    }
}
