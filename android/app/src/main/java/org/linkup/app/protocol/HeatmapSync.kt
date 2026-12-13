package org.linkup.app.protocol

import org.linkup.app.uplink.UplinkConfig
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.sqrt

/**
 * UPLINK-ANDROID: the HEAT path is buildable against a real backend now, so this is no longer a
 * hard-coded `false`. It is `true` exactly when the build carries a usable HTTPS cloud origin
 * (`BuildConfig.UPLINK_BASE_URL` via `UplinkConfig`), which is what makes the "Share crowd data"
 * switch in Settings honest: the switch is shown only when toggling it really enables
 * `POST /crowd` + `GET /heatmap`, and it is still OFF (opt-in) by default.
 */
object HeatmapSyncSettings {
    val ENABLED: Boolean get() = UplinkConfig.isConfigured
}

data class CrowdUplink(val zoneId: Int, val level: Int, val peopleRangeBucket: Int,
                       val windowEnd: Long, val publicKey: ByteArray, val signature: ByteArray)

object HeatmapUplink {
    fun signedBytes(zoneId: Int, level: Int, bucket: Int, windowEnd: Long, publicKey: ByteArray): ByteArray {
        require(zoneId in 0..63 && level in 0..4 && (bucket in 0..4 || bucket == 255))
        require(windowEnd in 0..0xffffffffL && publicKey.size == 32)
        return ByteBuffer.allocate(56).order(ByteOrder.BIG_ENDIAN)
            .put("linkup-heat-up-v1".toByteArray(Charsets.US_ASCII))
            .put(zoneId.toByte()).put(level.toByte()).put(bucket.toByte())
            .putInt(windowEnd.toInt()).put(publicKey).array()
    }

    fun sign(zoneId: Int, level: Int, bucket: Int, windowEnd: Long, seed: ByteArray): CrowdUplink {
        val pk = Ed25519Crypto.publicKeyFromSeed(seed)
        require(Ed25519Crypto.orgSrcId(pk).isValidUserId())
        val signature = Ed25519Crypto.sign(seed, signedBytes(zoneId, level, bucket, windowEnd, pk))
        return CrowdUplink(zoneId, level, bucket, windowEnd, pk, signature)
    }

    fun canUpload(sharing: Boolean, scanSeconds: Double, devices: Int, fixAge: Double,
                  accuracyM: Double, lastUpload: Long?, now: Long): Boolean =
        sharing && scanSeconds.isFinite() && scanSeconds >= 30 && devices >= 5 &&
            fixAge.isFinite() && fixAge in 0.0..120.0 && accuracyM.isFinite() &&
            accuracyM > 0 && accuracyM <= 30 && (lastUpload == null || abs(now - lastUpload) >= 60)
}

/** Inclusive polygon boundary, including the zero-length closing segment. Coordinates are lon, lat. */
object HeatZoneGeometry {
    fun attribute(zones: List<List<List<Pair<Double, Double>>>>, lon: Double, lat: Double,
                  accuracyM: Double, fixTimestampSec: Double, nowSec: Double): Int? {
        val age = nowSec - fixTimestampSec
        if (!age.isFinite() || age !in 0.0..120.0 || !accuracyM.isFinite() || accuracyM <= 0 || accuracyM > 30) return null
        return zones.indexOfFirst { contains(it, lon, lat) }.takeIf { it >= 0 }
    }

    fun contains(rings: List<List<Pair<Double, Double>>>, lon: Double, lat: Double): Boolean {
        if (!lon.isFinite() || !lat.isFinite() || rings.isEmpty()) return false
        return inside(rings[0], lon, lat) && rings.drop(1).none { inside(it, lon, lat) }
    }

    private fun inside(ring: List<Pair<Double, Double>>, x: Double, y: Double): Boolean {
        if (ring.size < 4) return false
        var result = false
        var previous = ring.last()
        for (current in ring) {
            val (ax, ay) = previous; val (bx, by) = current
            val dx = bx - ax; val dy = by - ay; val length2 = dx * dx + dy * dy
            val eps = 1e-12
            if (length2 <= eps * eps) {
                if (abs(x - ax) <= eps && abs(y - ay) <= eps) return true
            } else {
                val cross = (y - ay) * dx - (x - ax) * dy
                val dot = (x - ax) * dx + (y - ay) * dy
                if (abs(cross) <= eps * sqrt(length2) && dot >= -eps && dot <= length2 + eps) return true
            }
            if ((ay > y) != (by > y) && x < (bx - ax) * (y - ay) / (by - ay) + ax) result = !result
            previous = current
        }
        return result
    }
}

interface HeatmapSyncService {
    fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean
    fun fetchHeatmap(): ByteArray?

    /**
     * HEAT-GRID v2 `GET /grid?cell=`: the signed hop-0 frame bytes, or null for 404/no_grid_data and any
     * malformed body. Defaults to "not available" so existing mocks do not have to implement it.
     */
    fun fetchGrid(cellId: Long): ByteArray? = null

    /** HEAT-GRID v2 `POST /grid`: same opt-in gate as `POST /crowd`, signed with the crowd key. */
    fun postGrid(uplink: GridUplink): Boolean = false
}

/** Injectable sync loop. With no configured service it performs no network or mock calls. */
class HeatmapSyncCoordinator(private val service: HeatmapSyncService?) {
    private var lastPostAttempt: Long? = null
    private var lastFetchAttempt: Long? = null
    private var lastGridFetchAttempt: Long? = null
    private var lastGridPostAttempt: Long? = null

    fun run(nowSec: Long, sharingEnabled: Boolean, uplink: CrowdUplink?, acceptFrame: (ByteArray) -> Unit) {
        val target = service ?: return
        if (sharingEnabled && uplink != null && (lastPostAttempt == null || abs(nowSec - lastPostAttempt!!) >= 60)) {
            lastPostAttempt = nowSec
            runCatching { target.postCrowd(uplink, nowSec) }
        }
        if (lastFetchAttempt == null || nowSec - lastFetchAttempt!! >= 90) {
            lastFetchAttempt = nowSec
            runCatching { target.fetchHeatmap() }.getOrNull()?.let(acceptFrame)
        }
    }

    /**
     * HEAT-GRID v2 read loop: at most one `GET /grid` per 90 s (the server's own reemit cadence). A null
     * cell (no own fix yet) or a 404/no_grid_data body simply does nothing — never a made-up cell.
     */
    fun runGrid(nowSec: Long, cellId: Long?, acceptFrame: (ByteArray) -> Unit) {
        val target = service ?: return
        val cell = cellId ?: return
        if (lastGridFetchAttempt != null && nowSec - lastGridFetchAttempt!! < 90) return
        lastGridFetchAttempt = nowSec
        runCatching { target.fetchGrid(cell) }.getOrNull()?.let(acceptFrame)
    }

    /**
     * HEAT-GRID v2 write loop: at most one `POST /grid` per 60 s (same floor as `/crowd`). The caller builds
     * the signed uplink only when the opt-in + scan/density/fix gates pass; a null uplink does nothing.
     */
    fun runGridUplink(nowSec: Long, sharingEnabled: Boolean, uplink: GridUplink?) {
        val target = service ?: return
        if (!sharingEnabled || uplink == null) return
        if (lastGridPostAttempt != null && nowSec - lastGridPostAttempt!! < 60) return
        lastGridPostAttempt = nowSec
        runCatching { target.postGrid(uplink) }
    }
}
