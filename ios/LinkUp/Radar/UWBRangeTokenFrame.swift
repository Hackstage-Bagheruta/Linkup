#if DEBUG
import Foundation

// MARK: - UWB-FIND-TOKEN: the `RANGE` (0x08) carrier that moves an NIDiscoveryToken over the LinkUp BLE link

/// **DEBUG only.** `docs/spec/UWB-FINDING.md` §3.3 left `RANGE 0x08` as the lead's yes/no; on 2026-12-13 the
/// human lead asked for material direction now, so the carrier below exists — inside `#if DEBUG` and nowhere
/// else. In a Release build this file compiles to nothing: `0x08` stays "Other → drop" (`docs/SPEC.md` §5.1),
/// `FrameType` keeps its seven cases, and no symbol here exists to be called. `tools/release_leak_sweep.py`
/// plus `tools/ios/uwb_find_token_pure_tests.sh` (`testReleaseSourcesCarryNoTokenPath`) both check that shape
/// from the outside.
///
/// Why a raw carrier instead of a `LinkUpFrame`: a `LinkUpFrame` is relay machinery (`dst_id`, hop trace, TTL,
/// dedup, `sent_to`), and `UWB-FINDING` §3.4 rules that a token is never stored, never relayed and never
/// re-addressed. The carrier is instead an opaque blob that rides the **existing** GATT `INBOX` path — the same
/// `ChunkEncoder`/`ChunkReassembler` (`ios/LinkUp/Protocol/ChunkCodec.swift`) does the fragmentation, so a token
/// larger than one write is still size-safe, and nothing in `RelayEngine` ever parses it.
///
/// # Wire format (all big-endian, 24-byte header + payload)
///
/// | offset | size | field | rule |
/// |---|---|---|---|
/// | 0 | 1 | `frame_type` | `0x08` — the parked `RANGE` byte; a shipped build drops it as unknown |
/// | 1 | 1 | `version` | `0x01` |
/// | 2 | 1 | `kind` | `0x01` request · `0x02` response |
/// | 3 | 1 | `flags` | reserved, MUST be `0x00` |
/// | 4 | 16 | `nonce` | one per exchange, both directions of that exchange carry the same nonce |
/// | 20 | 1 | `chunk_index` | `0..<chunk_count` |
/// | 21 | 1 | `chunk_count` | `1...255`; a 420 B token is one chunk |
/// | 22 | 2 | `token_bytes` | total archived-token length, repeated in every chunk |
/// | 24 | n | payload | this chunk's slice of the archived token |
///
/// The archived token is the only thing a token carrier may hold: no distance, no bearing, no position, no
/// `src_id` beyond the BLE link that carried it (`UWB-FINDING` §3.4).
public enum UWBRangeCarrier {
    /// The parked `RANGE` frame type byte. Meaningless to every shipped build (unknown → drop).
    public static let frameTypeByte: UInt8 = 0x08
    public static let version: UInt8 = 0x01
    public static let headerBytes = 24
    /// The `nonce` field is exactly one `UUID` wide, so a carrier nonce is a request nonce and never a counter.
    public static let nonceBytes = 16

    /// `LinkUpBLEManager.maxFrameBytes`: the reassembler rejects a larger frame, so one carrier is capped there.
    public static let maxCarrierBytes = 512

    /// Header-free space left in one carrier. A 420 B archived token (the parked cap `UWB-FINDING` §3.1
    /// measures) plus this header is 444 B — one carrier, one chunk group, no extra round trip.
    public static let maxChunkPayload = maxCarrierBytes - headerBytes

    /// A token larger than this is refused instead of being spread over an unbounded number of carriers.
    public static let maxTokenBytes = 4096

    public enum Kind: UInt8, Equatable, Sendable, CaseIterable {
        case request = 0x01
        case response = 0x02
    }

    /// `true` when the bytes claim to be a RANGE carrier at all (type byte only — cheap, pre-parse).
    public static func looksLikeCarrier(_ data: Data) -> Bool {
        data.count >= headerBytes && data.first == frameTypeByte
    }
}

/// Why a carrier set could not be turned back into a token. Every case is a refusal, never a partial accept.
public enum UWBRangeTokenFrameError: Error, Equatable, Sendable {
    /// Not a `0x08` carrier (an ordinary LinkUp frame, or a foreign write).
    case notACarrier
    case badVersion(UInt8)
    case badKind(UInt8)
    case reservedFlagsSet(UInt8)
    case truncated(Int)
    /// Fewer than one chunk, index past the count, or duplicate indices.
    case chunkOutOfRange(index: Int, count: Int)
    case tooManyChunks(Int)
    /// The token is empty (nothing to range with) or beyond `maxTokenBytes`.
    case emptyToken
    case tokenTooLarge(Int)
    /// Chunks disagree on `kind`, `nonce`, `chunk_count` or `token_bytes`.
    case inconsistentChunks
    /// The reassembled payload length is not the `token_bytes` the header promised.
    case lengthMismatch(expected: Int, actual: Int)
    /// A chunk does not fit `maxCarrierBytes`.
    case carrierTooLarge(Int)
    /// The nonce is not the 16 bytes the header reserves for it.
    case badNonce(Int)
}

/// Pure encoder/decoder for the `RANGE` carrier. Foundation only — no CoreBluetooth, no NearbyInteraction,
/// so it runs in the Xcode test target *and* in the Linux harness (`tools/ios/uwb_find_token_pure_tests.sh`).
public enum UWBRangeTokenFrame {
    /// Splits one archived discovery token into carriers. Throws rather than emitting a half frame.
    public static func encode(kind: UWBRangeCarrier.Kind, nonce: Data, token: Data) throws -> [Data] {
        guard nonce.count == UWBRangeCarrier.nonceBytes else {
            throw UWBRangeTokenFrameError.badNonce(nonce.count)
        }
        guard !token.isEmpty else { throw UWBRangeTokenFrameError.emptyToken }
        guard token.count <= UWBRangeCarrier.maxTokenBytes else {
            throw UWBRangeTokenFrameError.tokenTooLarge(token.count)
        }
        let payloadCount = UWBRangeCarrier.maxChunkPayload
        let chunkCount = (token.count + payloadCount - 1) / payloadCount
        guard chunkCount >= 1, chunkCount <= Int(UInt8.max) else {
            throw UWBRangeTokenFrameError.tooManyChunks(chunkCount)
        }
        let bytes = [UInt8](token)
        let total = UInt16(token.count)
        var carriers: [Data] = []
        carriers.reserveCapacity(chunkCount)
        for index in 0..<chunkCount {
            let start = index * payloadCount
            let end = min(start + payloadCount, bytes.count)
            var carrier = Data()
            carrier.reserveCapacity(UWBRangeCarrier.headerBytes + (end - start))
            carrier.append(UWBRangeCarrier.frameTypeByte)
            carrier.append(UWBRangeCarrier.version)
            carrier.append(kind.rawValue)
            carrier.append(0) // flags
            carrier.append(nonce)
            carrier.append(UInt8(index))
            carrier.append(UInt8(chunkCount))
            carrier.append(UInt8((total >> 8) & 0xFF))
            carrier.append(UInt8(total & 0xFF))
            carrier.append(contentsOf: bytes[start..<end])
            carriers.append(carrier)
        }
        return carriers
    }

    /// Reads the header of one carrier. Used to group carriers by `(kind, nonce)` before reassembly.
    public static func header(_ carrier: Data) throws -> (kind: UWBRangeCarrier.Kind, nonce: Data,
                                                        index: Int, count: Int, tokenBytes: Int) {
        guard carrier.first == UWBRangeCarrier.frameTypeByte else {
            throw UWBRangeTokenFrameError.notACarrier
        }
        guard carrier.count >= UWBRangeCarrier.headerBytes else {
            throw UWBRangeTokenFrameError.truncated(carrier.count)
        }
        guard carrier.count <= UWBRangeCarrier.maxCarrierBytes else {
            throw UWBRangeTokenFrameError.carrierTooLarge(carrier.count)
        }
        let bytes = [UInt8](carrier)
        guard bytes[1] == UWBRangeCarrier.version else {
            throw UWBRangeTokenFrameError.badVersion(bytes[1])
        }
        guard let kind = UWBRangeCarrier.Kind(rawValue: bytes[2]) else {
            throw UWBRangeTokenFrameError.badKind(bytes[2])
        }
        guard bytes[3] == 0 else {
            throw UWBRangeTokenFrameError.reservedFlagsSet(bytes[3])
        }
        let nonce = Data(bytes[4..<(4 + UWBRangeCarrier.nonceBytes)])
        let index = Int(bytes[20])
        let count = Int(bytes[21])
        let tokenBytes = Int(bytes[22]) << 8 | Int(bytes[23])
        guard count >= 1, index < count else {
            throw UWBRangeTokenFrameError.chunkOutOfRange(index: index, count: count)
        }
        return (kind, nonce, index, count, tokenBytes)
    }

    /// Reassembles one carrier set into its token. Order-independent (carriers are index-addressed); every
    /// disagreement is a refusal, never a best-effort guess.
    public static func decode(_ carriers: [Data]) throws -> (kind: UWBRangeCarrier.Kind, nonce: Data, token: Data) {
        guard let first = carriers.first else { throw UWBRangeTokenFrameError.truncated(0) }
        let head = try header(first)
        guard head.tokenBytes > 0 else { throw UWBRangeTokenFrameError.emptyToken }
        guard head.tokenBytes <= UWBRangeCarrier.maxTokenBytes else {
            throw UWBRangeTokenFrameError.tokenTooLarge(head.tokenBytes)
        }
        var slices = [Int: Data](minimumCapacity: head.count)
        for carrier in carriers {
            let h = try header(carrier)
            guard h.kind == head.kind, h.nonce == head.nonce, h.count == head.count,
                  h.tokenBytes == head.tokenBytes else {
                throw UWBRangeTokenFrameError.inconsistentChunks
            }
            guard slices[h.index] == nil else {
                throw UWBRangeTokenFrameError.chunkOutOfRange(index: h.index, count: h.count)
            }
            slices[h.index] = carrier.subdata(in: UWBRangeCarrier.headerBytes..<carrier.count)
        }
        guard slices.count == head.count else {
            throw UWBRangeTokenFrameError.chunkOutOfRange(index: slices.count, count: head.count)
        }
        var token = Data()
        token.reserveCapacity(head.tokenBytes)
        for index in 0..<head.count {
            guard let slice = slices[index] else {
                throw UWBRangeTokenFrameError.chunkOutOfRange(index: index, count: head.count)
            }
            token.append(slice)
        }
        guard token.count == head.tokenBytes else {
            throw UWBRangeTokenFrameError.lengthMismatch(expected: head.tokenBytes, actual: token.count)
        }
        return (head.kind, head.nonce, token)
    }
}
#endif
