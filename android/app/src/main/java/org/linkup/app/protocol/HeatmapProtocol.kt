package org.linkup.app.protocol

import java.nio.ByteBuffer
import java.nio.ByteOrder

data class HeatmapSnapshot(val timestamp: Long, val levels: List<Int?>)

/** Strict HEAT-0 payload parsing. Signature verification is performed by OrgKeyStore. */
object HeatmapProtocol {
    /**
     * HEAT.md §5.5: a client applies a verified snapshot only when `created_at <= now + 60 s`.
     * PARITY-FIX-1 D4: this is enforced HERE (apply time), so the relay pipeline can use the
     * generic 300 s clock skew like iOS and still never let one future-dated frame block later
     * snapshots via `snapshot_at > latest`.
     */
    const val FUTURE_SKEW_SEC = 60L

    fun isApplicable(createdAt: Long, nowSec: Long): Boolean = createdAt <= nowSec + FUTURE_SKEW_SEC

    fun decodePayload(payload: ByteArray, createdAt: Long): HeatmapSnapshot? {
        if (payload.size < 9 || (payload[0].toInt() and 0xff) !in 1..8 ||
            payload[1] != BleSpec.BCAST_KIND_HEATMAP || payload[2].toInt() != 1) return null
        val timestamp = ByteBuffer.wrap(payload, 3, 4).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xffffffffL
        val count = payload[7].toInt() and 0xff
        if (timestamp != createdAt || count !in 1..64 || payload.size != 8 + (count + 1) / 2) return null
        val levels = ArrayList<Int?>(count)
        for (i in 0 until count) {
            val packed = payload[8 + i / 2].toInt() and 0xff
            val value = if (i % 2 == 0) packed shr 4 else packed and 15
            if (value !in 0..4 && value != 15) return null
            levels.add(if (value == 15) null else value)
        }
        if (count % 2 == 1 && (payload.last().toInt() and 15) != 15) return null
        return HeatmapSnapshot(timestamp, levels)
    }
}
