import Foundation

// MARK: - Chunk Encoder (§4)

public enum ChunkEncoderError: Error, Equatable, Sendable {
    case emptyFrame
    case writeSizeTooSmall(Int)
    case tooManyChunks(Int)
}

public enum ChunkEncoder {
    /// Splits a raw frame into BLE GATT write chunks using big-endian `>HBB` headers (`frame_seq`, `chunk_idx`, `chunk_count`).
    ///
    /// - Parameters:
    ///   - frame: Complete serialized frame bytes.
    ///   - frameSeq: Per `(central -> peripheral)` link sequence number (`0...65535`).
    ///   - writeSize: Usable write payload size `W` (`negotiated_MTU - 3`, minimum 20 at MTU 23).
    public static func chunk(
        frame: Data,
        frameSeq: UInt16,
        writeSize: Int
    ) throws -> [Data] {
        guard !frame.isEmpty else {
            throw ChunkEncoderError.emptyFrame
        }
        guard writeSize >= BLEConstants.minChunkSize else {
            throw ChunkEncoderError.writeSizeTooSmall(writeSize)
        }

        let maxPayload = writeSize - BLEConstants.chunkHeaderSize
        let chunkCount = (frame.count + maxPayload - 1) / maxPayload
        guard chunkCount <= BLEConstants.maxChunkCount else {
            throw ChunkEncoderError.tooManyChunks(chunkCount)
        }

        let bytes = [UInt8](frame)
        let seqHi = UInt8((frameSeq >> 8) & 0xFF)
        let seqLo = UInt8(frameSeq & 0xFF)
        let countByte = UInt8(chunkCount)

        var chunks = [Data]()
        chunks.reserveCapacity(chunkCount)

        var offset = 0
        for idx in 0..<chunkCount {
            let end = min(offset + maxPayload, bytes.count)
            var packet = Data()
            packet.reserveCapacity(BLEConstants.chunkHeaderSize + (end - offset))
            packet.append(seqHi)
            packet.append(seqLo)
            packet.append(UInt8(idx))
            packet.append(countByte)
            packet.append(contentsOf: bytes[offset..<end])
            chunks.append(packet)
            offset = end
        }

        return chunks
    }

    /// Non-throwing convenience wrapper returning `[]` on invalid inputs.
    public static func encode(
        frame: Data,
        frameSeq: UInt16,
        maxWriteSize: Int
    ) -> [Data] {
        (try? chunk(frame: frame, frameSeq: frameSeq, writeSize: maxWriteSize)) ?? []
    }
}

// MARK: - Chunk Reassembler (§4)

public enum ChunkDropReason: Equatable, Sendable {
    case chunkTooShort
    case invalidChunkCount
    case chunkIndexOutOfBounds
    case chunkCountMismatch
    case oversizedFrame
}

public enum ChunkIngestResult: Equatable, Sendable {
    case incomplete
    case complete(Data)
    case dropped(ChunkDropReason)
}

/// Reassembles incoming BLE GATT `INBOX` chunks per `(connectionId, frameSeq)` per BLE-SPEC v1.2 §4.
public final class ChunkReassembler {
    private struct AssemblyKey: Hashable {
        let connectionId: String
        let frameSeq: UInt16
    }

    private struct PartialFrame {
        let chunkCount: UInt8
        let startedAt: TimeInterval
        var chunks: [UInt8: Data]
    }

    private var inFlight: [AssemblyKey: PartialFrame] = [:]

    /// BUGHUNT-1 F3: hard cap on half-reassembled frames held at once.
    ///
    /// The assembly key is `(connectionId, frame_seq)` and `frame_seq` is 16 bits, so a peer that is willing to
    /// burn writes can otherwise open 65 536 assemblies (each an `[UInt8: Data]`) per connection, each living for
    /// the full 10 s `reassemblyTimeoutSec` window. Nothing time-critical runs on the BLE queue below this, so the
    /// memory has to be bounded here. 64 is far above what 4 concurrent centrals × in-order writes can legitimately
    /// need; the oldest assembly is evicted first.
    public static let maxInFlightAssemblies = 64

    public init() {}

    /// Number of currently incomplete frame assemblies.
    public var pendingCount: Int {
        inFlight.count
    }

    /// Ingests a single GATT write chunk for `connectionId`.
    ///
    /// Enforces all §4 rules:
    /// - Discards chunks shorter than 5 bytes.
    /// - Discards `frame_seq` on `chunk_count == 0`, `chunk_idx >= chunk_count`, or `chunk_count` mismatch.
    /// - Discards incomplete assemblies after 10 seconds (`BLEConstants.reassemblyTimeoutSec`).
    /// - Discards any reassembled frame larger than 512 bytes (`BLEConstants.maxFrameSize`).
    public func ingest(
        chunk: Data,
        connectionId: String,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> ChunkIngestResult {
        pruneExpired(now: now)

        guard chunk.count >= BLEConstants.minChunkSize else {
            return .dropped(.chunkTooShort)
        }

        let bytes = [UInt8](chunk)
        let frameSeq = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let chunkIdx = bytes[2]
        let chunkCount = bytes[3]
        let payloadSlice = Data(bytes[BLEConstants.chunkHeaderSize..<bytes.count])

        let key = AssemblyKey(connectionId: connectionId, frameSeq: frameSeq)

        guard chunkCount >= 1 else {
            inFlight.removeValue(forKey: key)
            return .dropped(.invalidChunkCount)
        }

        guard chunkIdx < chunkCount else {
            inFlight.removeValue(forKey: key)
            return .dropped(.chunkIndexOutOfBounds)
        }

        var partial: PartialFrame
        if let existing = inFlight[key] {
            guard existing.chunkCount == chunkCount else {
                inFlight.removeValue(forKey: key)
                return .dropped(.chunkCountMismatch)
            }
            partial = existing
        } else {
            partial = PartialFrame(chunkCount: chunkCount, startedAt: now, chunks: [:])
            // BUGHUNT-1 F3: bound the number of assemblies (oldest first) before adding a new one.
            if inFlight.count >= Self.maxInFlightAssemblies,
               let oldest = inFlight.min(by: { $0.value.startedAt < $1.value.startedAt })?.key {
                inFlight.removeValue(forKey: oldest)
            }
        }

        partial.chunks[chunkIdx] = payloadSlice

        if partial.chunks.count == Int(chunkCount) {
            inFlight.removeValue(forKey: key)

            var reassembled = Data()
            var totalBytes = 0
            for idx in UInt8(0)..<chunkCount {
                guard let slice = partial.chunks[idx] else {
                    return .incomplete
                }
                totalBytes += slice.count
                if totalBytes > BLEConstants.maxFrameSize {
                    return .dropped(.oversizedFrame)
                }
                reassembled.append(slice)
            }

            return .complete(reassembled)
        } else {
            inFlight[key] = partial
            return .incomplete
        }
    }

    /// Discards all incomplete reassemblies belonging to a disconnected peer/central.
    public func handleDisconnect(connectionId: String) {
        inFlight = inFlight.filter { $0.key.connectionId != connectionId }
    }

    /// BUGHUNT-1 F3: discards every incomplete reassembly (transport stop, test seam).
    public func removeAll() {
        inFlight.removeAll()
    }

    /// Discards all incomplete reassemblies older than `BLEConstants.reassemblyTimeoutSec` (10 s).
    public func pruneExpired(now: TimeInterval) {
        inFlight = inFlight.filter { now - $0.value.startedAt <= BLEConstants.reassemblyTimeoutSec }
    }

    /// Convenience overload accepting `UUID` connection handle and `Date` timestamp.
    public func ingest(chunk: Data, from connectionId: UUID, now: Date) -> Data? {
        switch ingest(chunk: chunk, connectionId: connectionId.uuidString, now: now.timeIntervalSince1970) {
        case let .complete(frame):
            return frame
        case .incomplete, .dropped:
            return nil
        }
    }

    /// Convenience overload accepting `Date` timestamp.
    public func pruneExpired(now: Date) {
        pruneExpired(now: now.timeIntervalSince1970)
    }
}
