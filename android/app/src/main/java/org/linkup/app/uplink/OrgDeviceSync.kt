package org.linkup.app.uplink

import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.AnnouncementApi
import org.linkup.app.protocol.AnnouncementResponse
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.OrgCloudCoordinator
import org.linkup.app.protocol.PostFrameResponse
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportSyncService
import org.linkup.app.protocol.ServerReportItem
import org.linkup.app.protocol.toLowerHex
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

/**
 * ORG-ANDROID (task `4971d189`): the online transport for LOW-6's existing sync interface.
 *
 * Implements `ReportSyncService` (`docs/spec/LOW-6.md` §6 — `postFrame` / `fetchActive`) and
 * [AnnouncementApi] over HTTPS against the build's cloud origin ([UplinkConfig], i.e.
 * `BuildConfig.UPLINK_BASE_URL`). It is a transport only:
 *
 * - the **payload is unchanged** — `{"frame":"<hex of the exact signed BCAST frame>"}`, nothing
 *   added, no rewrite, no new category/threshold/TTL (`LOW-6 §6` JSON contract);
 * - `POST /device/v1/frames` with `{"frame":"<hex>"}` carries every REPORT/VOTE/RESOLVE frame, which
 *   the server decodes with `core/reports/report.mjs` (never a second decoder);
 * - `GET /device/v1/reports/active?since=<unix>` returns the LOW-6 §6 shape (`server_time`,
 *   `reports`, `frames`), whose `reports` are the **exact** counts the UI shows without `~`;
 * - the **install token** (CONTRACT v0) is the anonymous per-install Ed25519 public key
 *   (`AnonymousReportKeyStore`, LOW-6 §5) in `Authorization: Bearer <64 hex>`, and the frame
 *   `msg_id` travels in `Idempotency-Key` so a resend after a lost response cannot duplicate a
 *   report or a vote.
 *
 * Failure discipline: nothing throws. Offline / DNS / TLS / timeout / non-2xx becomes
 * `PostFrameResponse(accepted = false, reason = "transport_error")` (retryable) or an empty
 * `ActiveReportsResponse`, so the BLE path is never blocked or crashed by the network.
 */
class OrgDeviceSync(
    baseUrl: String = UplinkConfig.baseUrl,
    private val timeoutMs: Int = DEFAULT_TIMEOUT_MS,
    private val installToken: () -> String?,
    private val userAgent: String = USER_AGENT,
) : ReportSyncService, AnnouncementApi {
    private val base: String? = UplinkConfig.resolve(baseUrl)

    /** False when this build/setting has no usable HTTPS backend; all calls are then no-ops. */
    val enabled: Boolean get() = base != null

    var lastStatusCode: Int? = null
        private set

    override fun postFrame(frame: ByteArray): PostFrameResponse {
        val root = base ?: return PostFrameResponse(false, reason = OrgCloudCoordinator.TRANSPORT_ERROR)
        val token = installToken()
        if (token.isNullOrBlank()) return PostFrameResponse(false, reason = "no_install_token")
        if (!ReportProtocol.isReportSyncFrame(frame)) {
            return PostFrameResponse(false, reason = "not_report_frame")
        }
        val idempotencyKey = frameMsgIdHex(frame)
        val body = JSONObject().put("frame", frame.toLowerHex()).toString()
        return try {
            val conn = open("$root$PATH_FRAMES", "POST", token, idempotencyKey)
            try {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                lastStatusCode = code
                if (code !in 200..299) return PostFrameResponse(false, reason = "http_$code")
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                parsePostResponse(raw)
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            lastStatusCode = -1
            PostFrameResponse(false, reason = OrgCloudCoordinator.TRANSPORT_ERROR)
        }
    }

    override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
        val root = base ?: return EMPTY
        return try {
            val since = URLEncoder.encode(sinceUnixSec.coerceAtLeast(0L).toString(), "UTF-8")
            val conn = open("$root$PATH_ACTIVE?since=$since", "GET", installToken())
            try {
                val code = conn.responseCode
                lastStatusCode = code
                if (code != 200) return EMPTY
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                parseActiveReports(JSONObject(raw))
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            lastStatusCode = -1
            EMPTY
        }
    }

    override fun getAnnouncements(sinceSec: Long): AnnouncementResponse {
        val root = base ?: return AnnouncementResponse(responded = false, status = -1, body = null)
        return try {
            val since = URLEncoder.encode(sinceSec.coerceAtLeast(0L).toString(), "UTF-8")
            val conn = open("$root/device/v1/announcements?since=$since", "GET", installToken())
            try {
                val code = conn.responseCode
                lastStatusCode = code
                if (code != 200) return AnnouncementResponse(responded = true, status = code, body = null)
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                AnnouncementResponse(responded = true, status = code, body = JSONObject(raw))
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            lastStatusCode = -1
            AnnouncementResponse(responded = false, status = -1, body = null)
        }
    }

    private fun open(
        url: String,
        method: String,
        installToken: String? = null,
        idempotencyKey: String? = null,
    ): HttpURLConnection =
        (URL(url).openConnection() as HttpURLConnection).apply {
            requestMethod = method
            connectTimeout = timeoutMs
            readTimeout = timeoutMs
            useCaches = false
            setRequestProperty("Accept", "application/json")
            setRequestProperty("User-Agent", userAgent)
            if (method == "POST") {
                doOutput = true
                setRequestProperty("Content-Type", "application/json; charset=utf-8")
            }
            installToken?.takeIf { it.isNotBlank() }?.let { setRequestProperty("Authorization", "Bearer $it") }
            idempotencyKey?.let { setRequestProperty("Idempotency-Key", it) }
        }

    companion object {
        /** Short enough to stay invisible to the user, long enough for a congested festival cell. */
        const val DEFAULT_TIMEOUT_MS = 5_000

        const val USER_AGENT = "LinkUp-Android/1.0 (+https://linkup.zuik.us.to)"

        private val EMPTY = ActiveReportsResponse(serverTime = 0L, reports = emptyList(), frames = emptyList())

        /** LOW-6 §6 (CONTRACT ruling 4bbac11d): one frame endpoint, no per-kind split. */
        const val PATH_FRAMES = "/device/v1/frames"

        /** LOW-6 §6: the authoritative active-report list with exact counts. */
        const val PATH_ACTIVE = "/device/v1/reports/active"

        /** LOW-6 §6: `{"accepted":true,"msg_id":"<hex>"}` or `{"accepted":false,"reason":"..."}`. */
        fun parsePostResponse(body: String): PostFrameResponse {
            val obj = runCatching { JSONObject(body) }.getOrNull()
                ?: return PostFrameResponse(accepted = false, reason = "invalid_json")
            val accepted = obj.optBoolean("accepted", false)
            val msgId = obj.optString("msg_id", "").takeIf { it.isNotEmpty() }
            val reason = obj.optString("reason", "").takeIf { it.isNotEmpty() }
            return PostFrameResponse(accepted = accepted, msgId = msgId, reason = if (accepted) null else reason)
        }

        /**
         * LOW-6 §6 `GET /v1/reports/active`: `server_time`, `reports[]` (`lat`/`lon` are 6 dp
         * strings, `status` is the LOW-6 wire name) and `frames[]` (hex). Malformed rows are
         * skipped, not fatal.
         */
        fun parseActiveReports(root: JSONObject): ActiveReportsResponse {
            val serverTime = root.optLong("server_time", 0L)
            val reports = ArrayList<ServerReportItem>()
            val array = root.optJSONArray("reports") ?: JSONArray()
            for (i in 0 until array.length()) {
                val obj = array.optJSONObject(i) ?: continue
                val reportId = obj.optString("report_id", "")
                if (reportId.length != 16) continue
                // CONTRACT (4bbac11d): categories are codes 0..9; anything else is dropped.
                val category = obj.optInt("category", -1)
                if (category !in 0..9) continue
                // `lat`/`lon` are 6 dp strings; a row without usable coordinates is dropped here
                // (and again by ReportStore.applyServerReports as defence in depth).
                val lat = obj.optString("lat", "")
                val lon = obj.optString("lon", "")
                if (lat.toDoubleOrNull() == null || lon.toDoubleOrNull() == null) continue
                reports.add(
                    ServerReportItem(
                        reportId = reportId,
                        category = category,
                        lat = lat,
                        lon = lon,
                        createdAt = obj.optLong("created_at", 0L),
                        expiresAt = obj.optLong("expires_at", 0L),
                        yes = obj.optInt("yes", 0),
                        no = obj.optInt("no", 0),
                        status = obj.optString("status", ""),
                    ),
                )
            }
            val frames = ArrayList<ByteArray>()
            val frameArray = root.optJSONArray("frames") ?: JSONArray()
            for (i in 0 until frameArray.length()) {
                val hex = frameArray.optString(i, "")
                val bytes = hex.hexToBytesOrNull() ?: continue
                if (bytes.size > BleSpec.HEADER_SIZE) frames.add(bytes)
            }
            return ActiveReportsResponse(serverTime = serverTime, reports = reports, frames = frames)
        }

        /** The frame's `msg_id` (8 B at offset 6..13) as 16 lowercase hex: the idempotency key. */
        fun frameMsgIdHex(frame: ByteArray): String? {
            if (frame.size < 14) return null
            return frame.copyOfRange(6, 14).toLowerHex()
        }
    }
}
