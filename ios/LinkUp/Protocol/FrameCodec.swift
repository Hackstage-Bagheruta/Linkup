import Foundation

// MARK: - Frame Types & Flags (§5.1, §5.3)

public enum FrameType: UInt8, Equatable, Hashable, Sendable {
    case msg = 0x01
    case receipt = 0x02
    case bcast = 0x03
    case loc = 0x04
    case friendReq = 0x05
    case friendAck = 0x06
    case friendConfirm = 0x07

    /// True for frame types that carry a trailing 64-byte Ed25519 signature (§5.2).
    public var hasTrailingSignature: Bool {
        switch self {
        case .bcast, .friendReq, .friendAck, .friendConfirm:
            return true
        case .msg, .receipt, .loc:
            return false
        }
    }

    /// True for v1.3 direct-only frames (`max_hops == 0`, `hop_count == 0`, never relayed).
    public var isDirectOnly: Bool {
        switch self {
        case .loc, .friendReq, .friendAck, .friendConfirm:
            return true
        case .msg, .receipt, .bcast:
            return false
        }
    }

    /// True for frames eligible for store-and-forward relaying (`MSG`, `RECEIPT`, `BCAST`).
    public var isRelayable: Bool {
        !isDirectOnly
    }
}

public struct FrameFlags: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Bit 0: request a delivery RECEIPT (MSG only).
    public static let needsReceipt = FrameFlags(rawValue: 0x01)
}

public enum BroadcastKind: UInt8, Equatable, Hashable, Sendable {
    case alert = 0x01
    case stageUpdate = 0x02
    /// LOW-6 (BLE-SPEC v1.4, docs/spec/LOW-6.md §2): map issue reports.
    case issueReport = 0x03
    case issueVote = 0x04
    case issueResolve = 0x05
    /// HEAT-0 (BLE-SPEC v1.6 proposal, docs/spec/HEAT.md §5): crowd heatmap per zone, org/server key 1..8.
    case heatmap = 0x06

    /// LOW-6 kinds. Their key_id / length / content rules are checked in `IssueReportCodec` at the §6.1
    /// verify step, so a malformed one is dropped (as `broadcast_kind`) without being relayed or deduped.
    public var isIssueReportKind: Bool {
        self == .issueReport || self == .issueVote || self == .issueResolve
    }
}

// MARK: - Stage Update & Widget Seed (§5.4)

public struct StageUpdate: Codable, Equatable, Hashable, Sendable {
    public let stage: String
    public let act: String
    public let next: String?
    public let queueMin: Int?
    public let crowd: Int?

    public enum CodingKeys: String, CodingKey {
        case stage
        case act
        case next
        case queueMin = "queue_min"
        case crowd
    }

    public init(
        stage: String,
        act: String,
        next: String? = nil,
        queueMin: Int? = nil,
        crowd: Int? = nil
    ) {
        self.stage = stage
        self.act = act
        self.next = next
        self.queueMin = queueMin
        self.crowd = crowd
    }

    /// Validates §5.4 field constraints: required non-empty `stage`/`act`, `queue_min >= 0`, `crowd` in `0...4`.
    public var isValid: Bool {
        guard !stage.isEmpty, !act.isEmpty else { return false }
        if let queueMin, queueMin < 0 { return false }
        if let crowd, !(0...4).contains(crowd) { return false }
        return true
    }
}

/// Top-level schema of `fixtures/widget-seed.json`.
public struct WidgetSeed: Codable, Equatable, Sendable {
    public let stages: [StageUpdate]

    public init(stages: [StageUpdate]) {
        self.stages = stages
    }
}

// MARK: - Parsed Broadcast Payload (§5.3)

public struct BroadcastPayload: Equatable, Hashable, Sendable {
    public let keyId: UInt8
    public let kind: BroadcastKind
    public let body: Data

    public init(keyId: UInt8, kind: BroadcastKind, body: Data) {
        self.keyId = keyId
        self.kind = kind
        self.body = body
    }

    public var alertText: String? {
        guard kind == .alert else { return nil }
        return String(data: body, encoding: .utf8)
    }

    public func decodeStageUpdate() throws -> StageUpdate {
        guard kind == .stageUpdate else {
            throw FrameValidationError.unknownBroadcastKind(kind.rawValue)
        }
        let update = try JSONDecoder().decode(StageUpdate.self, from: body)
        guard update.isValid else {
            throw FrameValidationError.invalidBroadcastBody
        }
        return update
    }

    public func encode() -> Data {
        var data = Data()
        data.reserveCapacity(2 + body.count)
        data.append(keyId)
        data.append(kind.rawValue)
        data.append(body)
        return data
    }
}

// MARK: - Parsed Pairing Payloads (v1.3 §5.3)

public struct FriendReqPayload: Equatable, Hashable, Sendable {
    public let senderIk: Data
    public let senderXpk: Data
    public let qrProof: Data
    public let displayName: String

    public init(senderIk: Data, senderXpk: Data, qrProof: Data, displayName: String) {
        self.senderIk = senderIk
        self.senderXpk = senderXpk
        self.qrProof = qrProof
        self.displayName = displayName
    }

    public func encode() throws -> Data {
        guard senderIk.count == 32, senderXpk.count == 32, qrProof.count == 16 else {
            throw FrameValidationError.invalidFieldLength("FriendReqPayload")
        }
        let nameBytes = Data(displayName.utf8)
        guard nameBytes.count >= BLEConstants.minDisplayNameBytes,
              nameBytes.count <= BLEConstants.maxDisplayNameBytes else {
            throw FrameValidationError.invalidPayloadLength(81 + nameBytes.count)
        }
        var out = Data()
        out.reserveCapacity(81 + nameBytes.count)
        out.append(senderIk)
        out.append(senderXpk)
        out.append(qrProof)
        out.append(UInt8(nameBytes.count))
        out.append(nameBytes)
        return out
    }

    public static func decode(_ data: Data) throws -> FriendReqPayload {
        guard data.count >= 82, data.count <= 113 else {
            throw FrameValidationError.invalidPayloadLength(data.count)
        }
        let bytes = [UInt8](data)
        let senderIk = Data(bytes[0..<32])
        let senderXpk = Data(bytes[32..<64])
        let qrProof = Data(bytes[64..<80])
        let nameLen = Int(bytes[80])
        guard nameLen >= BLEConstants.minDisplayNameBytes,
              nameLen <= BLEConstants.maxDisplayNameBytes,
              bytes.count == 81 + nameLen else {
            throw FrameValidationError.invalidPayloadLength(data.count)
        }
        let nameData = Data(bytes[81..<(81 + nameLen)])
        guard let displayName = String(data: nameData, encoding: .utf8), !displayName.isEmpty else {
            throw FrameValidationError.invalidUTF8Payload
        }
        return FriendReqPayload(
            senderIk: senderIk,
            senderXpk: senderXpk,
            qrProof: qrProof,
            displayName: displayName
        )
    }
}

public struct FriendAckPayload: Equatable, Hashable, Sendable {
    public let reqMsgId: Data
    public let nonceB: Data
    public let ackProof: Data

    public init(reqMsgId: Data, nonceB: Data, ackProof: Data) {
        self.reqMsgId = reqMsgId
        self.nonceB = nonceB
        self.ackProof = ackProof
    }

    public func encode() throws -> Data {
        guard reqMsgId.count == 8, nonceB.count == 16, ackProof.count == 16 else {
            throw FrameValidationError.invalidFieldLength("FriendAckPayload")
        }
        var out = Data()
        out.reserveCapacity(40)
        out.append(reqMsgId)
        out.append(nonceB)
        out.append(ackProof)
        return out
    }

    public static func decode(_ data: Data) throws -> FriendAckPayload {
        guard data.count == 40 else {
            throw FrameValidationError.invalidPayloadLength(data.count)
        }
        let bytes = [UInt8](data)
        return FriendAckPayload(
            reqMsgId: Data(bytes[0..<8]),
            nonceB: Data(bytes[8..<24]),
            ackProof: Data(bytes[24..<40])
        )
    }
}

public struct FriendConfirmPayload: Equatable, Hashable, Sendable {
    public let reqMsgId: Data
    public let confirmProof: Data

    public init(reqMsgId: Data, confirmProof: Data) {
        self.reqMsgId = reqMsgId
        self.confirmProof = confirmProof
    }

    public func encode() throws -> Data {
        guard reqMsgId.count == 8, confirmProof.count == 16 else {
            throw FrameValidationError.invalidFieldLength("FriendConfirmPayload")
        }
        var out = Data()
        out.reserveCapacity(24)
        out.append(reqMsgId)
        out.append(confirmProof)
        return out
    }

    public static func decode(_ data: Data) throws -> FriendConfirmPayload {
        guard data.count == 24 else {
            throw FrameValidationError.invalidPayloadLength(data.count)
        }
        let bytes = [UInt8](data)
        return FriendConfirmPayload(
            reqMsgId: Data(bytes[0..<8]),
            confirmProof: Data(bytes[8..<24])
        )
    }
}

// MARK: - Validation Errors (§5)

public enum FrameValidationError: Error, Equatable, Sendable {
    case oversized(Int)
    case truncatedHeader(Int)
    case unknownVersion(UInt8)
    case unknownType(UInt8)
    case maxHopsExceeded(UInt8)
    case hopCountExceedsMaxHops(hopCount: UInt8, maxHops: UInt8)
    case invalidTTL(UInt16)
    case invalidSource
    case invalidDestination
    case lengthMismatch(expected: Int, actual: Int)
    case invalidPayloadLength(Int)
    case unknownBroadcastKind(UInt8)
    case invalidBroadcastBody
    case invalidUTF8Payload
    case invalidFieldLength(String)
    case cannotRelay
}

// MARK: - LinkUpFrame (§5, §7.1, §6.3)

public struct LinkUpFrame: Equatable, Hashable, Sendable {
    public let version: UInt8
    public let type: FrameType
    public let rawFlags: UInt8
    public let hopCount: UInt8
    public let maxHops: UInt8
    public let reserved: UInt8
    public let msgId: Data
    public let createdAt: UInt32
    public let ttlSec: UInt16
    public let srcId: Data
    public let dstId: Data
    public let hopTrace: [Data]
    public let payload: Data
    public let signature: Data?

    /// Interpreted flags (bits 1–7 ignored on receive per §5.1).
    public var flags: FrameFlags {
        FrameFlags(rawValue: rawFlags & 0x01)
    }

    /// Expiry timestamp in Unix seconds (`created_at + ttl_sec`).
    public var expiresAt: UInt64 {
        UInt64(createdAt) + UInt64(ttlSec)
    }

    /// UTF-8 message text when `type == .msg`.
    public var messageText: String? {
        guard type == .msg else { return nil }
        return String(data: payload, encoding: .utf8)
    }

    /// Acknowledged `msg_id` (8 bytes) when `type == .receipt`.
    public var receiptAcknowledgedMsgId: Data? {
        guard type == .receipt, payload.count == BLEConstants.receiptPayloadSize else { return nil }
        return payload
    }

    /// Structured broadcast payload when `type == .bcast`.
    public var broadcastPayload: BroadcastPayload? {
        guard type == .bcast,
              payload.count >= BLEConstants.minBcastPayloadSize else {
            return nil
        }
        let bytes = [UInt8](payload)
        guard let kind = BroadcastKind(rawValue: bytes[1]) else {
            return nil
        }
        return BroadcastPayload(
            keyId: bytes[0],
            kind: kind,
            body: Data(bytes[2..<bytes.count])
        )
    }

    /// Structured payload when `type == .friendReq` (`0x05`).
    public var friendReqPayload: FriendReqPayload? {
        guard type == .friendReq else { return nil }
        return try? FriendReqPayload.decode(payload)
    }

    /// Structured payload when `type == .friendAck` (`0x06`).
    public var friendAckPayload: FriendAckPayload? {
        guard type == .friendAck else { return nil }
        return try? FriendAckPayload.decode(payload)
    }

    /// Structured payload when `type == .friendConfirm` (`0x07`).
    public var friendConfirmPayload: FriendConfirmPayload? {
        guard type == .friendConfirm else { return nil }
        return try? FriendConfirmPayload.decode(payload)
    }

    /// Exact 38-byte wire header (used as AAD for `LOC` AEAD encryption/decryption per §7.3).
    public var headerBytes: Data {
        var out = Data()
        out.reserveCapacity(BLEConstants.headerSize)
        out.append(version)
        out.append(type.rawValue)
        out.append(rawFlags)
        out.append(hopCount)
        out.append(maxHops)
        out.append(reserved)
        out.append(msgId)
        Self.appendUInt32BE(createdAt, to: &out)
        Self.appendUInt16BE(ttlSec, to: &out)
        out.append(srcId)
        out.append(dstId)
        Self.appendUInt16BE(UInt16(payload.count), to: &out)
        return out
    }

    public init(
        version: UInt8 = BLEConstants.version,
        type: FrameType,
        flags: FrameFlags = [],
        hopCount: UInt8 = 0,
        maxHops: UInt8 = BLEConstants.defaultMaxHops,
        reserved: UInt8 = 0x00,
        msgId: Data,
        createdAt: UInt32,
        ttlSec: UInt16,
        srcId: Data,
        dstId: Data,
        hopTrace: [Data] = [],
        payload: Data,
        signature: Data? = nil
    ) {
        self.version = version
        self.type = type
        self.rawFlags = (type == .msg) ? (flags.rawValue & 0x01) : 0x00
        self.hopCount = hopCount
        self.maxHops = maxHops
        self.reserved = reserved
        self.msgId = msgId
        self.createdAt = createdAt
        self.ttlSec = ttlSec
        self.srcId = srcId
        self.dstId = dstId
        self.hopTrace = hopTrace
        self.payload = payload
        self.signature = signature
    }

    /// Internal initializer preserving exact `rawFlags` and `reserved` bytes from wire decode
    /// so `signedBytes()` reproduces the exact received header for Ed25519 verification.
    private init(
        version: UInt8,
        type: FrameType,
        rawFlags: UInt8,
        hopCount: UInt8,
        maxHops: UInt8,
        reserved: UInt8,
        msgId: Data,
        createdAt: UInt32,
        ttlSec: UInt16,
        srcId: Data,
        dstId: Data,
        hopTrace: [Data],
        payload: Data,
        signature: Data?
    ) {
        self.version = version
        self.type = type
        self.rawFlags = rawFlags
        self.hopCount = hopCount
        self.maxHops = maxHops
        self.reserved = reserved
        self.msgId = msgId
        self.createdAt = createdAt
        self.ttlSec = ttlSec
        self.srcId = srcId
        self.dstId = dstId
        self.hopTrace = hopTrace
        self.payload = payload
        self.signature = signature
    }

    // MARK: - Encoding (§5.1, §5.2)

    /// Encodes the frame in big-endian network byte order after validating all §5 invariants.
    public func encode() throws -> Data {
        try validateForEncode()

        let sigLen = type.hasTrailingSignature ? BLEConstants.signatureSize : 0
        let totalLen = BLEConstants.headerSize + (8 * Int(hopCount)) + payload.count + sigLen
        guard totalLen <= BLEConstants.maxFrameSize else {
            throw FrameValidationError.oversized(totalLen)
        }

        var out = Data()
        out.reserveCapacity(totalLen)

        // Fixed 38-byte header (big-endian)
        out.append(headerBytes)

        // Hop Trace (8 * hop_count bytes)
        for hop in hopTrace {
            out.append(hop)
        }

        // Payload
        out.append(payload)

        // Optional 64-byte Ed25519 signature (BCAST, FRIEND_REQ, FRIEND_ACK, FRIEND_CONFIRM)
        if type.hasTrailingSignature, let sig = signature {
            out.append(sig)
        }

        return out
    }

    // MARK: - Decoding & Full §5 Validation

    /// Decodes and validates a raw wire frame against every rule in BLE-SPEC v1.2 §5.
    public static func decode(_ data: Data) throws -> LinkUpFrame {
        // Check max frame size first so oversized frames report `.oversized` rather than payload_len.
        if data.count > BLEConstants.maxFrameSize {
            throw FrameValidationError.oversized(data.count)
        }
        if data.count < BLEConstants.headerSize {
            throw FrameValidationError.truncatedHeader(data.count)
        }

        let bytes = [UInt8](data)

        // 0: version
        let version = bytes[0]
        guard version == BLEConstants.version else {
            throw FrameValidationError.unknownVersion(version)
        }

        // 1: type
        let typeByte = bytes[1]
        guard let type = FrameType(rawValue: typeByte) else {
            throw FrameValidationError.unknownType(typeByte)
        }

        // 2: flags, 3: hop_count, 4: max_hops, 5: reserved
        let rawFlags = bytes[2]
        let hopCount = bytes[3]
        let maxHops = bytes[4]
        let reserved = bytes[5]

        if type.isDirectOnly {
            guard (rawFlags & 0x01) == 0 else {
                throw FrameValidationError.invalidFieldLength("flags")
            }
            guard maxHops == 0 else {
                throw FrameValidationError.maxHopsExceeded(maxHops)
            }
        } else {
            guard maxHops <= BLEConstants.maxHops else {
                throw FrameValidationError.maxHopsExceeded(maxHops)
            }
        }
        guard hopCount <= maxHops else {
            throw FrameValidationError.hopCountExceedsMaxHops(hopCount: hopCount, maxHops: maxHops)
        }

        // 6..13: msg_id
        let msgId = Data(bytes[6..<14])

        // 14..17: created_at (u32 BE)
        let createdAt = readUInt32BE(bytes, at: 14)

        // 18..19: ttl_sec (u16 BE)
        let ttlSec = readUInt16BE(bytes, at: 18)
        guard Self.isValidTTL(ttlSec, for: type) else {
            throw FrameValidationError.invalidTTL(ttlSec)
        }

        // 20..27: src_id
        let srcId = Data(bytes[20..<28])
        guard srcId != BLEConstants.zeroId, srcId != BLEConstants.broadcastId else {
            throw FrameValidationError.invalidSource
        }

        // 28..35: dst_id
        let dstId = Data(bytes[28..<36])
        guard dstId != BLEConstants.zeroId else {
            throw FrameValidationError.invalidDestination
        }
        if type == .bcast {
            guard dstId == BLEConstants.broadcastId else {
                throw FrameValidationError.invalidDestination
            }
        } else {
            guard dstId != BLEConstants.broadcastId else {
                throw FrameValidationError.invalidDestination
            }
        }

        // 36..37: payload_len (u16 BE)
        let payloadLen = Int(readUInt16BE(bytes, at: 36))

        // Exact length check (§5.2)
        let hopTraceLen = BLEConstants.userIdLength * Int(hopCount)
        let sigLen = type.hasTrailingSignature ? BLEConstants.signatureSize : 0
        let expectedLen = BLEConstants.headerSize + hopTraceLen + payloadLen + sigLen
        guard bytes.count == expectedLen else {
            throw FrameValidationError.lengthMismatch(expected: expectedLen, actual: bytes.count)
        }

        // Extract hop trace
        var hopTrace = [Data]()
        hopTrace.reserveCapacity(Int(hopCount))
        var cursor = BLEConstants.headerSize
        for _ in 0..<Int(hopCount) {
            hopTrace.append(Data(bytes[cursor..<(cursor + BLEConstants.userIdLength)]))
            cursor += BLEConstants.userIdLength
        }

        // Extract payload
        let payload = Data(bytes[cursor..<(cursor + payloadLen)])
        cursor += payloadLen

        // Type-specific payload validation (§5.3)
        try validatePayload(type: type, payload: payload)

        // Extract signature (BCAST, FRIEND_REQ, FRIEND_ACK, FRIEND_CONFIRM)
        let signature: Data? = type.hasTrailingSignature
            ? Data(bytes[cursor..<(cursor + BLEConstants.signatureSize)])
            : nil

        return LinkUpFrame(
            version: version,
            type: type,
            rawFlags: rawFlags,
            hopCount: hopCount,
            maxHops: maxHops,
            reserved: reserved,
            msgId: msgId,
            createdAt: createdAt,
            ttlSec: ttlSec,
            srcId: srcId,
            dstId: dstId,
            hopTrace: hopTrace,
            payload: payload,
            signature: signature
        )
    }

    // MARK: - Signing Bytes (§7.1)

    /// Returns the 38-byte header with `hop_count` (offset 3) set to `0x00`, followed by `payload`.
    /// Hop Trace and signature are excluded so relays do not invalidate organizer signatures.
    public func signedBytes() -> Data {
        var out = Data()
        out.reserveCapacity(BLEConstants.headerSize + payload.count)
        out.append(version)
        out.append(type.rawValue)
        out.append(rawFlags)
        out.append(0x00) // hop_count zeroed per §7.1
        out.append(maxHops)
        out.append(reserved)
        out.append(msgId)
        Self.appendUInt32BE(createdAt, to: &out)
        Self.appendUInt16BE(ttlSec, to: &out)
        out.append(srcId)
        out.append(dstId)
        Self.appendUInt16BE(UInt16(payload.count), to: &out)
        out.append(payload)
        return out
    }

    // MARK: - Relay Transformation (§6.1 steps 7–8)

    /// Returns a copy of this frame relayed by `relayId`: appends `relayId` to `hopTrace`
    /// and increments `hopCount` by 1 without modifying any other bytes.
    public func relayed(by relayId: Data) throws -> LinkUpFrame {
        guard PeerIdentity.isValidUserId(relayId) else {
            throw FrameValidationError.invalidFieldLength("relayId")
        }
        guard type.isRelayable,
              hopCount < maxHops,
              dstId != relayId,
              srcId != relayId,
              !hopTrace.contains(relayId) else {
            throw FrameValidationError.cannotRelay
        }

        // RANGE-CARRIER-RX-PEER relies on this: an originator always writes hop_count 0 and only this relay path
        // raises it, so a verified hop-0 frame names the phone that wrote it (CentralPeerBinder).
        let newHopCount = hopCount + 1
        let sigLen = type.hasTrailingSignature ? BLEConstants.signatureSize : 0
        let newTotalLen = BLEConstants.headerSize + (8 * Int(newHopCount)) + payload.count + sigLen
        guard newTotalLen <= BLEConstants.maxFrameSize else {
            throw FrameValidationError.oversized(newTotalLen)
        }

        return LinkUpFrame(
            version: version,
            type: type,
            rawFlags: rawFlags,
            hopCount: newHopCount,
            maxHops: maxHops,
            reserved: reserved,
            msgId: msgId,
            createdAt: createdAt,
            ttlSec: ttlSec,
            srcId: srcId,
            dstId: dstId,
            hopTrace: hopTrace + [relayId],
            payload: payload,
            signature: signature
        )
    }

    // MARK: - Hop Trace Display (§6.3)

    /// Formats `src → trace[0] → trace[1] → me`, resolving known `user_id`s via `nameResolver`
    /// and falling back to the first 4 bytes in lowercase hex.
    public func hopTraceDisplay(
        ownId: Data,
        nameResolver: (Data) -> String?
    ) -> String {
        func label(for id: Data) -> String {
            if id == ownId {
                return "me"
            }
            if let resolved = nameResolver(id), !resolved.isEmpty {
                return resolved
            }
            return Data(id.prefix(4)).hexString
        }

        var nodes = [String]()
        nodes.reserveCapacity(hopTrace.count + 2)
        nodes.append(label(for: srcId))
        for hop in hopTrace {
            nodes.append(label(for: hop))
        }
        if dstId == ownId || dstId == BLEConstants.broadcastId {
            nodes.append("me")
        } else {
            nodes.append(label(for: dstId))
        }
        return nodes.joined(separator: " → ")
    }

    // MARK: - Helpers

    private func validateForEncode() throws {
        guard version == BLEConstants.version else {
            throw FrameValidationError.unknownVersion(version)
        }
        if type.isDirectOnly {
            guard rawFlags == 0 else {
                throw FrameValidationError.invalidFieldLength("flags")
            }
            guard maxHops == 0 else {
                throw FrameValidationError.maxHopsExceeded(maxHops)
            }
        } else {
            guard maxHops <= BLEConstants.maxHops else {
                throw FrameValidationError.maxHopsExceeded(maxHops)
            }
        }
        guard hopCount <= maxHops else {
            throw FrameValidationError.hopCountExceedsMaxHops(hopCount: hopCount, maxHops: maxHops)
        }
        guard hopTrace.count == Int(hopCount) else {
            throw FrameValidationError.invalidFieldLength("hopTrace")
        }
        guard msgId.count == BLEConstants.msgIdLength else {
            throw FrameValidationError.invalidFieldLength("msgId")
        }
        guard Self.isValidTTL(ttlSec, for: type) else {
            throw FrameValidationError.invalidTTL(ttlSec)
        }
        guard srcId.count == BLEConstants.userIdLength,
              srcId != BLEConstants.zeroId,
              srcId != BLEConstants.broadcastId else {
            throw FrameValidationError.invalidSource
        }
        guard dstId.count == BLEConstants.userIdLength,
              dstId != BLEConstants.zeroId else {
            throw FrameValidationError.invalidDestination
        }
        if type == .bcast {
            guard dstId == BLEConstants.broadcastId else {
                throw FrameValidationError.invalidDestination
            }
        } else {
            guard dstId != BLEConstants.broadcastId else {
                throw FrameValidationError.invalidDestination
            }
        }
        if type.hasTrailingSignature {
            guard let sig = signature, sig.count == BLEConstants.signatureSize else {
                throw FrameValidationError.invalidFieldLength("signature")
            }
        } else {
            guard signature == nil else {
                throw FrameValidationError.invalidFieldLength("signature")
            }
        }
        for hop in hopTrace {
            guard hop.count == BLEConstants.userIdLength else {
                throw FrameValidationError.invalidFieldLength("hopTrace entry")
            }
        }
        try Self.validatePayload(type: type, payload: payload)
    }

    private static func isValidTTL(_ ttlSec: UInt16, for type: FrameType) -> Bool {
        switch type {
        case .msg, .receipt, .bcast:
            return BLEConstants.ttlRange.contains(ttlSec)
        case .loc, .friendAck, .friendConfirm:
            return (1...60).contains(ttlSec)
        case .friendReq:
            return (1...600).contains(ttlSec)
        }
    }

    private static func validatePayload(type: FrameType, payload: Data) throws {
        let len = payload.count
        switch type {
        case .msg:
            guard len >= BLEConstants.minMsgPayloadSize,
                  len <= BLEConstants.maxMsgPayloadSize else {
                throw FrameValidationError.invalidPayloadLength(len)
            }
            guard String(data: payload, encoding: .utf8) != nil else {
                throw FrameValidationError.invalidUTF8Payload
            }

        case .receipt:
            guard len == BLEConstants.receiptPayloadSize else {
                throw FrameValidationError.invalidPayloadLength(len)
            }

        case .bcast:
            guard len >= BLEConstants.minBcastPayloadSize,
                  len <= BLEConstants.maxBcastPayloadSize else {
                throw FrameValidationError.invalidPayloadLength(len)
            }
            let bytes = [UInt8](payload)
            guard let kind = BroadcastKind(rawValue: bytes[1]) else {
                throw FrameValidationError.unknownBroadcastKind(bytes[1])
            }
            let bodyLen = len - 2
            let bodyData = Data(bytes[2..<len])
            switch kind {
            case .alert:
                guard bodyLen >= BLEConstants.minBcastAlertBodySize,
                      bodyLen <= BLEConstants.maxBcastAlertBodySize else {
                    throw FrameValidationError.invalidPayloadLength(len)
                }
                guard String(data: bodyData, encoding: .utf8) != nil else {
                    throw FrameValidationError.invalidUTF8Payload
                }

            case .stageUpdate:
                guard bodyLen >= BLEConstants.minBcastStageBodySize,
                      bodyLen <= BLEConstants.maxBcastStageBodySize else {
                    throw FrameValidationError.invalidPayloadLength(len)
                }
                guard String(data: bodyData, encoding: .utf8) != nil else {
                    throw FrameValidationError.invalidUTF8Payload
                }

            case .issueReport, .issueVote, .issueResolve:
                // LOW-6: fixed-size binary payloads, validated by IssueReportCodec (verify step).
                break

            case .heatmap:
                // HEAT-0: packed binary payload, validated by HeatmapCodec (verify step).
                break
            }

        case .loc:
            guard len == 44 else {
                throw FrameValidationError.invalidPayloadLength(len)
            }

        case .friendReq:
            _ = try FriendReqPayload.decode(payload)

        case .friendAck:
            _ = try FriendAckPayload.decode(payload)

        case .friendConfirm:
            _ = try FriendConfirmPayload.decode(payload)
        }
    }

    private static func readUInt16BE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
    }

    private static func readUInt32BE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
