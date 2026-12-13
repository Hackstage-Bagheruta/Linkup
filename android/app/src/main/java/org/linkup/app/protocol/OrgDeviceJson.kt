package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject

/**
 * ORG-ANDROID (task `4971d189`): the JSON contract of the four frozen `/device/v1` routes
 * (`docs/ops/ORGANIZER-PLATFORM.md` §5 @ d67ef9d), in one place so nothing else in the app parses
 * or invents a wire shape.
 *
 * | Route | Direction | Shape |
 * |---|---|---|
 * | `POST /device/v1/enroll` | out | {@link OrgEnroll} — `{install_pubkey, sig}`, 55-byte preimage |
 * | `POST /device/v1/frames` | out | `{"frame":"<hex>"}` → `{accepted, msg_id}` |
 * | `GET /device/v1/reports/active?since=` | in | `{server_time, reports[], frames[]}` |
 * | `GET /device/v1/announcements?since=` | in | `{server_time, announcements[]}` |
 *
 * Three rules are enforced here and nowhere else:
 *
 * 1. **`category` is an integer `0..9`** (LOW-6 §3). `10..255` is dropped, never mapped to a label.
 * 2. **`lat` / `lon` are 6-decimal strings**, never floats — no binary drift between Node/Swift/Kotlin.
 * 3. **Unknown keys are tolerated** (forward compatibility), so a server that adds a field cannot
 *    break an older build, while a *missing* mandatory field makes the single row unusable.
 *
 * There is no severity, no note, no photo and no map picking anywhere in this file: the frozen
 * report surface is the 44-byte LOW-6 REPORT payload, built by [ReportProtocol] and posted as a
 * frame ([ReportSyncService.postFrame]).
 */
object OrgDeviceJson {
    const val PATH_FRAMES = "/device/v1/frames"
    const val PATH_ACTIVE = "/device/v1/reports/active"
    const val PATH_ANNOUNCEMENTS = "/device/v1/announcements"

    const val KEY_FRAME = "frame"
    const val KEY_ACCEPTED = "accepted"
    const val KEY_MSG_ID = "msg_id"
    const val KEY_REASON = "reason"
    const val KEY_SERVER_TIME = "server_time"
    const val KEY_REPORTS = "reports"
    const val KEY_FRAMES = "frames"
    const val KEY_ANNOUNCEMENTS = "announcements"

    const val KEY_REPORT_ID = "report_id"
    const val KEY_CATEGORY = "category"
    const val KEY_LAT = "lat"
    const val KEY_LON = "lon"
    const val KEY_CREATED_AT = "created_at"
    const val KEY_EXPIRES_AT = "expires_at"
    const val KEY_YES = "yes"
    const val KEY_NO = "no"
    const val KEY_STATUS = "status"

    const val KEY_KIND = "kind"
    const val KEY_KEY_ID = "key_id"
    const val KEY_TTL_SEC = "ttl_sec"
    const val KEY_PRIORITY = "priority"
    const val KEY_FRAME_HEX = "frame_hex"

    /** `{"accepted":true,"msg_id":"<16 hex>"}` or `{"accepted":false,"reason":"<decode reason>"}`. */
    fun parsePostFrameResponse(body: String): PostFrameResponse {
        val obj = runCatching { JSONObject(body) }.getOrNull()
            ?: return PostFrameResponse(accepted = false, reason = "invalid_json")
        val accepted = obj.optBoolean(KEY_ACCEPTED, false)
        val msgId = obj.optString(KEY_MSG_ID, "").takeIf { it.isNotEmpty() }
        val reason = obj.optString(KEY_REASON, "").takeIf { it.isNotEmpty() }
        return PostFrameResponse(accepted = accepted, msgId = msgId, reason = if (accepted) null else reason)
    }

    /** `{"frame":"<hex>"}` — the exact signed bytes, never re-encoded, never re-signed. */
    fun encodePostFrame(frame: ByteArray): String =
        JSONObject().put(KEY_FRAME, frame.toLowerHex()).toString()

    /**
     * LOW-6 §6 `GET /device/v1/reports/active`: `server_time`, `reports[]` and `frames[]`.
     * A row that cannot be used (bad id, `category` outside `0..9`, non-numeric `lat`/`lon`) is
     * skipped, not fatal — one broken row must not empty the feed.
     */
    fun parseActiveReports(root: JSONObject): ActiveReportsResponse {
        val serverTime = root.optLong(KEY_SERVER_TIME, 0L)
        val reports = ArrayList<ServerReportItem>()
        val array = root.optJSONArray(KEY_REPORTS) ?: JSONArray()
        for (i in 0 until array.length()) {
            val obj = array.optJSONObject(i) ?: continue
            reports.add(parseServerReport(obj) ?: continue)
        }
        val frames = ArrayList<ByteArray>()
        val frameArray = root.optJSONArray(KEY_FRAMES) ?: JSONArray()
        for (i in 0 until frameArray.length()) {
            val hex = frameArray.optString(i, "")
            val bytes = hexOrNull(hex) ?: continue
            if (bytes.size > BleSpec.HEADER_SIZE) frames.add(bytes)
        }
        return ActiveReportsResponse(serverTime = serverTime, reports = reports, frames = frames)
    }

    /** One `reports[]` row of §5.2, or null when the row is unusable. */
    fun parseServerReport(obj: JSONObject?): ServerReportItem? {
        if (obj == null) return null
        val reportId = obj.optString(KEY_REPORT_ID, "")
        if (reportId.length != 16 || !reportId.all { it.isDigit() || it in 'a'..'f' }) return null
        // LOW-6 §3: ten numeric categories, codes 0..9. 10..255 is dropped, unknown -> dropped.
        val category = obj.optInt(KEY_CATEGORY, -1)
        if (category !in 0..9) return null
        // Typed as JSON strings on purpose: a float lat/lon is not the frozen shape (§5.2), and
        // `optString` would silently coerce one into "43.971234" and hide the drift.
        val lat = obj.opt(KEY_LAT) as? String ?: return null
        val lon = obj.opt(KEY_LON) as? String ?: return null
        if (!isSixDecimalCoordinate(lat) || !isSixDecimalCoordinate(lon)) return null
        val createdAt = obj.optLong(KEY_CREATED_AT, 0L)
        if (createdAt <= 0L) return null
        return ServerReportItem(
            reportId = reportId,
            category = category,
            lat = lat,
            lon = lon,
            createdAt = createdAt,
            expiresAt = obj.optLong(KEY_EXPIRES_AT, 0L),
            yes = obj.optInt(KEY_YES, 0).coerceAtLeast(0),
            no = obj.optInt(KEY_NO, 0).coerceAtLeast(0),
            status = obj.optString(KEY_STATUS, ""),
        )
    }

    /**
     * `lat`/`lon` are 6-decimal strings (§5.2). Anything else (a float, an empty string, a
     * different precision) is not the frozen shape and the row is dropped rather than guessed at.
     */
    fun isSixDecimalCoordinate(value: String): Boolean {
        val dot = value.indexOf('.')
        if (dot < 1 || value.length != dot + 7) return false
        return value.all { it.isDigit() || it == '.' } && value.count { it == '.' } == 1
    }

    /**
     * Strict hex decode: even length and hex digits only. Returns null instead of throwing, because
     * every caller of this function is parsing something that arrived over the network.
     */
    fun hexOrNull(hex: String): ByteArray? {
        if (hex.isEmpty() || hex.length % 2 != 0) return null
        return runCatching { hex.hexToBytes() }.getOrNull()
    }

    /** The frame's `msg_id` (8 bytes at offset 6..13) as 16 lowercase hex: the idempotency key. */
    fun frameMsgIdHex(frame: ByteArray): String? {
        if (frame.size < 14) return null
        return frame.copyOfRange(6, 14).toLowerHex()
    }

    /** The `?since=` query value; negative cursors are clamped to 0 (§5.2/§5.3). */
    fun sinceQuery(sinceUnixSec: Long): String = sinceUnixSec.coerceAtLeast(0L).toString()
}

/**
 * Announcement feed of `GET /device/v1/announcements?since=` (§5.3); implemented over HTTPS by
 * `OrgDeviceSync`, faked in tests. The coordinator only ever sees the parsed body.
 */
interface AnnouncementApi {
    fun getAnnouncements(sinceSec: Long): AnnouncementResponse
}

/** Response of `GET /device/v1/announcements` — [responded] false when the request never landed. */
data class AnnouncementResponse(
    val responded: Boolean,
    val status: Int,
    val body: JSONObject?,
)

/**
 * Enroll transport of `POST /device/v1/enroll` (§5.0). Separate from [ReportSyncService] because
 * enroll happens once per install while frames are posted forever.
 */
interface EnrollApi {
    /** True when the 55-byte preimage signature was accepted (`201`) or the key was already enrolled. */
    fun enroll(): Boolean
}
