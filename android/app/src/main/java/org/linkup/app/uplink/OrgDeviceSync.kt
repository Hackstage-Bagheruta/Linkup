package org.linkup.app.uplink

import org.json.JSONObject
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.AnnouncementApi
import org.linkup.app.protocol.AnnouncementResponse
import org.linkup.app.protocol.EnrollApi
import org.linkup.app.protocol.OrgDeviceJson
import org.linkup.app.protocol.OrgEnroll
import org.linkup.app.protocol.PostFrameResponse
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportSyncService
import org.linkup.app.protocol.toLowerHex
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder

/**
 * ORG-ANDROID (task `4971d189`): the HTTPS transport of the four frozen `/device/v1` routes
 * (`docs/ops/ORGANIZER-PLATFORM.md` §5 @ d67ef9d).
 *
 * It is a transport only — every byte on the wire is defined elsewhere:
 *
 * - the **frame** comes from [ReportProtocol] (`buildReportFrame` / `buildVoteFrame` /
 *   `buildResolveFrame`, the same encoder the BLE path uses), and is posted verbatim as
 *   `{"frame":"<hex>"}`; the server decodes it with `core/reports/report.mjs` (never a second
 *   decoder on either side);
 * - the **enroll signature** is [OrgEnroll] (`"linkup-device-enroll-v1" || pubkey(32)`, 55 bytes);
 * - the **bearer token** is that install pubkey in hex — the LOW-6 §5 anonymous reporting key, so
 *   there is no account, no opaque token and no expiry;
 * - `reports/active` and `announcements` bodies are parsed by [OrgDeviceJson] and
 *   `OrgAnnouncementFeed`; nothing here interprets a category, a status or a priority.
 *
 * Failure discipline: **nothing throws**. Offline / DNS / TLS / timeout / non-2xx becomes
 * `PostFrameResponse(accepted = false, reason = "transport_error")` (retryable), an empty
 * `ActiveReportsResponse`, or `AnnouncementResponse(responded = false)`, so a dead network can never
 * block, crash or delay the BLE path. Every call is short-timeout and runs on the caller's worker
 * thread.
 */
class OrgDeviceSync(
    baseUrl: String = UplinkConfig.baseUrl,
    private val timeoutMs: Int = DEFAULT_TIMEOUT_MS,
    private val installSeed32: () -> ByteArray?,
    private val userAgent: String = USER_AGENT,
) : ReportSyncService, AnnouncementApi, EnrollApi {
    private val base: String? = UplinkConfig.resolve(baseUrl)

    /** False when this build/setting has no usable HTTPS backend; all calls are then no-ops. */
    val enabled: Boolean get() = base != null

    var lastStatusCode: Int? = null
        private set

    /** 64 lowercase hex: the bearer (§3) and the enroll payload's `install_pubkey`. */
    fun installToken(): String? =
        runCatching { installSeed32()?.let { OrgEnroll.publicKeyHex(it) } }.getOrNull()

    override fun enroll(): Boolean {
        val root = base ?: return false
        val seed = runCatching { installSeed32() }.getOrNull() ?: return false
        val tag = "$root${OrgEnroll.PATH_ENROLL}"
        return try {
            val pub = org.linkup.app.protocol.Ed25519Crypto.publicKeyFromSeed(seed)
            val body = JSONObject()
                .put(OrgEnroll.KEY_INSTALL_PUBKEY, pub.toLowerHex())
                .put(OrgEnroll.KEY_SIG, OrgEnroll.sign(seed).toLowerHex())
                .toString()
            val conn = open(tag, "POST", bearer = pub.toLowerHex())
            try {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                lastStatusCode = code
                // 201 = freshly enrolled, 200 = the server treats a repeat as idempotent (§5.0).
                code in 200..299
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            lastStatusCode = -1
            false
        }
    }

    override fun postFrame(frame: ByteArray): PostFrameResponse {
        val root = base ?: return PostFrameResponse(false, reason = TRANSPORT_ERROR)
        val token = installToken()
        if (token.isNullOrBlank()) return PostFrameResponse(false, reason = "no_install_token")
        if (!ReportProtocol.isReportSyncFrame(frame)) {
            return PostFrameResponse(false, reason = "not_report_frame")
        }
        val idempotencyKey = OrgDeviceJson.frameMsgIdHex(frame)
        val body = OrgDeviceJson.encodePostFrame(frame)
        return try {
            val conn = open("$root${OrgDeviceJson.PATH_FRAMES}", "POST", bearer = token, idempotencyKey = idempotencyKey)
            try {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                val code = conn.responseCode
                lastStatusCode = code
                if (code !in 200..299) return PostFrameResponse(false, reason = "http_$code")
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                OrgDeviceJson.parsePostFrameResponse(raw)
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            lastStatusCode = -1
            PostFrameResponse(false, reason = TRANSPORT_ERROR)
        }
    }

    override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
        val root = base ?: return EMPTY
        return try {
            val since = URLEncoder.encode(OrgDeviceJson.sinceQuery(sinceUnixSec), "UTF-8")
            val conn = open("$root${OrgDeviceJson.PATH_ACTIVE}?since=$since", "GET", bearer = installToken())
            try {
                val code = conn.responseCode
                lastStatusCode = code
                if (code != 200) return EMPTY
                val raw = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
                val root2 = runCatching { JSONObject(raw) }.getOrNull() ?: return EMPTY
                OrgDeviceJson.parseActiveReports(root2)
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
            val since = URLEncoder.encode(OrgDeviceJson.sinceQuery(sinceSec), "UTF-8")
            val conn = open("$root${OrgDeviceJson.PATH_ANNOUNCEMENTS}?since=$since", "GET", bearer = installToken())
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
        bearer: String? = null,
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
            bearer?.takeIf { it.isNotBlank() }?.let { setRequestProperty("Authorization", "Bearer $it") }
            idempotencyKey?.let { setRequestProperty("Idempotency-Key", it) }
        }

    companion object {
        /** Short enough to stay invisible to the user, long enough for a congested festival cell. */
        const val DEFAULT_TIMEOUT_MS = 5_000

        const val USER_AGENT = "LinkUp-Android/1.0 (+https://linkup.zuik.us.to)"

        /** `PostFrameResponse.reason` for "the network failed, retry me" (same constant as the coordinator). */
        const val TRANSPORT_ERROR = "transport_error"

        private val EMPTY = ActiveReportsResponse(serverTime = 0L, reports = emptyList(), frames = emptyList())
    }
}
