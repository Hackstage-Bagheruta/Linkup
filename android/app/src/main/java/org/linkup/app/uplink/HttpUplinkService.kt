package org.linkup.app.uplink

import org.json.JSONObject
import org.linkup.app.protocol.CrowdUplink
import org.linkup.app.protocol.HeatmapSyncService
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.net.HttpURLConnection
import java.net.URL
import java.util.Base64

/**
 * UPLINK-ANDROID: the HTTPS implementation of the HEAT-3 [HeatmapSyncService] contract
 * (`docs/spec/HEAT.md` §3 `POST /crowd`, §6 `GET /heatmap`) against the build's cloud backend
 * ([UplinkConfig], i.e. `BuildConfig.UPLINK_BASE_URL`).
 *
 * Two invariants, both enforced here rather than at the call sites:
 *
 * 1. **Never throws / never blocks.** Offline, DNS failure, TLS error, timeout, non-2xx status and
 *    malformed bodies all return `false` / `null`. The BLE transport runs on other threads and does
 *    not depend on this class, so a dead network can never stall or crash the BLE path. (The
 *    coordinator additionally wraps both calls in `runCatching`.)
 * 2. **HTTPS only.** A base URL that does not resolve to a bare `https://` origin disables the
 *    service ([enabled] is `false`) and every call short-circuits without opening a socket.
 *
 * What is uploaded stays exactly HEAT §3.1: zone id, coarse level, coarse people bucket, window end
 * and the anonymous per-install Ed25519 key + signature. No coordinates, no `user_id`, no name, and
 * no BLE address ever reaches this class — it is only given a pre-signed [CrowdUplink].
 */
class HttpUplinkService(
    baseUrl: String = UplinkConfig.baseUrl,
    private val timeoutMs: Int = DEFAULT_TIMEOUT_MS,
) : HeatmapSyncService {
    private val base: String? = UplinkConfig.resolve(baseUrl)

    /** False when this build/setting has no usable HTTPS backend; all calls are then no-ops. */
    val enabled: Boolean get() = base != null

    override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean {
        val root = base ?: return false
        val body = JSONObject()
            .put("zone_id", uplink.zoneId)
            .put("level", uplink.level)
            .put("people_range_bucket", uplink.peopleRangeBucket)
            .put("window_end", uplink.windowEnd)
            .put("install_pubkey", uplink.publicKey.toLowerHex())
            .put("sig", uplink.signature.toLowerHex())
            .toString()
        return try {
            val conn = (URL("$root/crowd").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                doOutput = true
                useCaches = false
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setRequestProperty("Accept", "application/json")
            }
            try {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                conn.responseCode in 200..299
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            // §3: a failed upload is simply skipped; the next window tries again.
            false
        }
    }

    override fun fetchHeatmap(): ByteArray? {
        val root = base ?: return null
        return try {
            val conn = (URL("$root/heatmap").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                useCaches = false
                setRequestProperty("Accept", "application/json")
            }
            try {
                if (conn.responseCode != 200) return null
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                decodeHeatmapFetchBody(JSONObject(raw))
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            null
        }
    }

    /** HEAT-GRID v2 `POST /grid` (HEAT-GRID §4.1), signed with the PRIV-KEYLINK crowd key. */
    override fun postGrid(uplink: org.linkup.app.protocol.GridUplink): Boolean {
        val root = base ?: return false
        val body = JSONObject()
            .put("cell_id", uplink.cellId)
            .put("level", uplink.level)
            .put("people_bucket", uplink.peopleBucket)
            .put("window_end", uplink.windowEnd)
            .put("install_pubkey", uplink.publicKey.toLowerHex())
            .put("sig", uplink.signature.toLowerHex())
            .toString()
        return try {
            val conn = (URL("$root/grid").openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                doOutput = true
                useCaches = false
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
                setRequestProperty("Accept", "application/json")
            }
            try {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                conn.responseCode in 200..299
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            // Same rule as /crowd: a failed upload is skipped and retried on the next window.
            false
        }
    }

    /**
     * HEAT-GRID v2 `GET /grid?cell=`: returns the signed frame bytes from `frame_hex`. 404 (`not_found`) and
     * `no_grid_data` are ordinary "no data" answers, not errors; a malformed body is ignored the same way.
     */
    override fun fetchGrid(cellId: Long): ByteArray? {
        val root = base ?: return null
        return try {
            val conn = (URL("$root/grid?cell=$cellId").openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                useCaches = false
                setRequestProperty("Accept", "application/json")
            }
            try {
                if (conn.responseCode != 200) return null
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                val parsed = org.linkup.app.protocol.HeatGridSync.parseResponse(raw) ?: return null
                parsed.frameHex.hexToBytesOrNull()
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        /** Short enough to stay invisible to the user, long enough for a slow mobile network. */
        const val DEFAULT_TIMEOUT_MS = 5_000
    }
}

/**
 * Unpacks a `GET /heatmap` JSON body (`docs/spec/HEAT.md` §6).
 *
 * `frame_hex` is authoritative (lowercase hex of the exact hop-0 signed BCAST frame); `frame_b64` is
 * accepted as a fallback. Nothing is trusted here: the caller re-verifies the Ed25519 signature on
 * the exact same `decodeHeatmapFrame` + `org_keys.json` path as BLE, so this only unpacks bytes and
 * rejects obvious junk. Returns `null` for any malformed shape instead of throwing.
 */
internal fun decodeHeatmapFetchBody(obj: JSONObject): ByteArray? {
    val hex = obj.optString("frame_hex", "")
    val bytes = if (hex.isNotEmpty()) {
        hex.hexToBytesOrNull() ?: return null
    } else {
        val b64 = obj.optString("frame_b64", "")
        if (b64.isEmpty()) return null
        try {
            Base64.getDecoder().decode(b64)
        } catch (_: IllegalArgumentException) {
            return null
        }
    }
    // HEAT §5.4: the smallest legal frame is the 38-byte header plus a payload; anything shorter
    // cannot be a signed HEATMAP broadcast.
    return bytes.takeIf { it.size > HEATMAP_HEADER_LEN }
}

/** HEAT §5.2: the fixed 38-byte BCAST header, the shortest thing that could carry a frame. */
internal const val HEATMAP_HEADER_LEN = 38

internal fun String.hexToBytesOrNull(): ByteArray? =
    if (isEmpty() || length % 2 != 0) null else runCatching { hexToBytes() }.getOrNull()
