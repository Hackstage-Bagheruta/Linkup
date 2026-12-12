package org.linkup.app.protocol

import java.io.ByteArrayOutputStream

/**
 * §4 Chunk layer: splits frames <= 512 B into single-ATT-write chunks and reassembles
 * incoming chunks per (connection, frame_seq).
 */
object ChunkCodec {
    /**
     * Splits [frame] into chunks sized to fit [usableWriteSize] (W = min(mtu - 3, 512)).
     * Each chunk has a 4-byte big-endian header: frame_seq (u16), chunk_idx (u8), chunk_count (u8).
     */
    fun splitFrame(frame: ByteArray, frameSeq: Int, usableWriteSize: Int): List<ByteArray> {
        require(frame.isNotEmpty()) { "Cannot chunk an empty frame" }
        require(usableWriteSize >= BleSpec.MIN_CHUNK_BYTES) {
            "usableWriteSize must be >= ${BleSpec.MIN_CHUNK_BYTES}, got $usableWriteSize"
        }
        val sliceSize = usableWriteSize - BleSpec.CHUNK_HEADER_SIZE
        val chunkCount = (frame.size + sliceSize - 1) / sliceSize
        require(chunkCount in 1..BleSpec.MAX_CHUNK_COUNT) {
            "Chunk count $chunkCount out of range 1..255"
        }

        val seq = frameSeq and 0xFFFF
        val out = ArrayList<ByteArray>(chunkCount)
        var offset = 0
        for (idx in 0 until chunkCount) {
            val end = minOf(offset + sliceSize, frame.size)
            val len = end - offset
            val chunk = ByteArray(BleSpec.CHUNK_HEADER_SIZE + len)
            chunk[0] = ((seq ushr 8) and 0xFF).toByte()
            chunk[1] = (seq and 0xFF).toByte()
            chunk[2] = (idx and 0xFF).toByte()
            chunk[3] = (chunkCount and 0xFF).toByte()
            System.arraycopy(frame, offset, chunk, BleSpec.CHUNK_HEADER_SIZE, len)
            out.add(chunk)
            offset = end
        }
        return out
    }
}

sealed class ReassemblyResult {
    data object Pending : ReassemblyResult()
    data class Complete(val frameBytes: ByteArray) : ReassemblyResult()
    data class Discarded(val reason: String) : ReassemblyResult()
}

/**
 * Per-(connection, frame_seq) chunk reassembler enforcing §4 rules:
 * - Drops chunks < 5 bytes
 * - Drops invalid chunk_count (0), chunk_idx >= chunk_count, or chunk_count mismatch
 * - Discards incomplete reassemblies after 10 s or on disconnect
 * - Discards reassembled frames > 512 bytes
 */
class ChunkReassembler(
    private val timeoutMs: Long = BleSpec.REASSEMBLY_TIMEOUT_MS,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private data class Key(val connectionId: String, val frameSeq: Int)

    private class Buffer(
        val chunkCount: Int,
        var lastUpdatedMs: Long,
        val chunks: Array<ByteArray?> = arrayOfNulls(chunkCount),
        var receivedCount: Int = 0,
        var totalPayloadBytes: Int = 0,
    )

    private val active = HashMap<Key, Buffer>()

    @Synchronized
    fun onChunk(connectionId: String, chunk: ByteArray): ReassemblyResult {
        val now = clockMs()
        pruneExpiredLocked(now)

        // §4: A chunk shorter than 5 bytes is discarded.
        if (chunk.size < BleSpec.MIN_CHUNK_BYTES) {
            return ReassemblyResult.Discarded("chunk_too_short")
        }

        val frameSeq = ((chunk[0].toInt() and 0xFF) shl 8) or (chunk[1].toInt() and 0xFF)
        val chunkIdx = chunk[2].toInt() and 0xFF
        val chunkCount = chunk[3].toInt() and 0xFF
        val key = Key(connectionId, frameSeq)

        if (chunkCount == 0 || chunkIdx >= chunkCount) {
            active.remove(key)
            return ReassemblyResult.Discarded("invalid_chunk_index_or_count")
        }

        val slice = chunk.copyOfRange(BleSpec.CHUNK_HEADER_SIZE, chunk.size)
        val existing = active[key]
        val buf = if (existing == null) {
            Buffer(chunkCount = chunkCount, lastUpdatedMs = now).also { active[key] = it }
        } else {
            if (existing.chunkCount != chunkCount) {
                active.remove(key)
                return ReassemblyResult.Discarded("chunk_count_mismatch")
            }
            existing.lastUpdatedMs = now
            existing
        }

        val prev = buf.chunks[chunkIdx]
        if (prev == null) {
            buf.chunks[chunkIdx] = slice
            buf.receivedCount += 1
            buf.totalPayloadBytes += slice.size
        } else if (!prev.contentEquals(slice)) {
            active.remove(key)
            return ReassemblyResult.Discarded("conflicting_duplicate_chunk")
        }

        if (buf.totalPayloadBytes > BleSpec.MAX_FRAME_SIZE) {
            active.remove(key)
            return ReassemblyResult.Discarded("frame_oversized")
        }

        if (buf.receivedCount < buf.chunkCount) {
            return ReassemblyResult.Pending
        }

        active.remove(key)
        val out = ByteArrayOutputStream(buf.totalPayloadBytes)
        for (i in 0 until buf.chunkCount) {
            out.write(buf.chunks[i]!!)
        }
        val frame = out.toByteArray()
        if (frame.size > BleSpec.MAX_FRAME_SIZE) {
            return ReassemblyResult.Discarded("frame_oversized")
        }
        return ReassemblyResult.Complete(frame)
    }

    @Synchronized
    fun onDisconnect(connectionId: String) {
        val it = active.entries.iterator()
        while (it.hasNext()) {
            if (it.next().key.connectionId == connectionId) {
                it.remove()
            }
        }
    }

    @Synchronized
    fun activeBufferCount(): Int {
        pruneExpiredLocked(clockMs())
        return active.size
    }

    private fun pruneExpiredLocked(nowMs: Long) {
        val it = active.entries.iterator()
        while (it.hasNext()) {
            if (nowMs - it.next().value.lastUpdatedMs > timeoutMs) {
                it.remove()
            }
        }
    }
}
