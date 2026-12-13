package org.linkup.app.protocol

import org.json.JSONObject

/** One verified v2 grid snapshot, as the map layer consumes it. */
data class HeatGridSnapshot(
    val timestamp: Long,
    val expiresAt: Long,
    val cells: List<HeatGrid.PayloadCell>,
)

/**
 * `GET /grid` response (HEAT-GRID §4.2): the same shape as `GET /heatmap` but version 2 and a cell grid.
 * The body carries the signed hop-0 BCAST frame; [decodeFrame] verifies it exactly like the BLE path
 * (signature before the payload is trusted) so a server or relay cannot inject an unsigned grid.
 */
data class GridResponse(
    val version: Int,
    val snapshotAt: Long,
    val ttlSec: Long,
    val reemitSec: Long,
    val cellCount: Int,
    val frameHex: String,
)

object HeatGridSync {
    /** Parses the JSON body; null means "not a usable v2 response" (the caller shows no data, never cells). */
    fun parseResponse(body: String): GridResponse? {
        val json = runCatching { JSONObject(body) }.getOrNull() ?: return null
        if (json.optInt("version", -1) != HeatGrid.PAYLOAD_VERSION) return null
        val snapshotAt = json.optLong("snapshot_at", -1L)
        val ttlSec = json.optLong("ttl_sec", -1L)
        val reemitSec = json.optLong("reemit_sec", -1L)
        val cellCount = json.optInt("cell_count", -1)
        if (snapshotAt <= 0L || ttlSec <= 0L || reemitSec < 0L) return null
        if (cellCount !in 1..HeatGrid.MAX_CELLS_PER_PAYLOAD) return null
        val frameHex = json.optString("frame_hex", "")
        if (frameHex.isEmpty() || frameHex.length % 2 != 0) return null
        if (!frameHex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) return null
        return GridResponse(
            version = HeatGrid.PAYLOAD_VERSION,
            snapshotAt = snapshotAt,
            ttlSec = ttlSec,
            reemitSec = reemitSec,
            cellCount = cellCount,
            frameHex = frameHex,
        )
    }

    /**
     * Full response: hex -> signed frame -> grid, then the response's own `snapshot_at` and `cell_count`
     * must agree with the signed payload. A body cannot claim a different snapshot than the frame carries.
     */
    fun decodeResponse(
        response: GridResponse,
        orgKeyStore: OrgKeyStore,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): HeatGridSnapshot? {
        val raw = runCatching { response.frameHex.hexToBytes() }.getOrNull() ?: return null
        val snapshot = decodeFrame(raw, orgKeyStore, nowSec) ?: return null
        if (snapshot.timestamp != response.snapshotAt) return null
        if (snapshot.cells.size != response.cellCount) return null
        return snapshot
    }

    /**
     * Verifies the response's signed frame and decodes the grid.
     *
     * Order matches the BLE receive pipeline: §5 wire shape -> expiry -> organizer signature -> payload.
     * A v2 payload inside a v1 frame or vice versa is rejected by the version byte, never reinterpreted.
     */
    fun decodeFrame(
        raw: ByteArray,
        orgKeyStore: OrgKeyStore,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): HeatGridSnapshot? {
        val decoded = FrameCodec.decode(raw) as? FrameDecodeResult.Ok ?: return null
        val frame = decoded.frame
        if (frame.type != FrameType.BCAST || frame.bcastKind != BcastKind.HEATMAP) return null
        if (nowSec > frame.expiresAt) return null
        if (orgKeyStore.verifyBroadcast(frame) !is BroadcastVerifyResult.Valid) return null
        val payload = HeatGrid.decodeGridPayload(frame.payload) as? HeatGrid.DecodeResult.Ok ?: return null
        // The response's snapshot_at and the signed payload's timestamp must be the same statement.
        if (payload.snapshotAt != frame.createdAt) return null
        return HeatGridSnapshot(timestamp = payload.snapshotAt, expiresAt = frame.expiresAt, cells = payload.cells)
    }
}
