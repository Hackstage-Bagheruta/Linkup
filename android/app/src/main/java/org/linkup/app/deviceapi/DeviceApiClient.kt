package org.linkup.app.deviceapi

import org.json.JSONObject
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.PostFrameResponse
import org.linkup.app.protocol.ReportSyncService
import org.linkup.app.protocol.toLowerHex
import org.linkup.app.uplink.UplinkConfig
import java.net.HttpURLConnection
import java.net.URL
import kotlin.math.abs

/**
 * Minimal seam for polling `/device/v1/announcements`, implemented by [DeviceApiClient].
 */
interface AnnouncementsFetcher {
    val configured: Boolean
    fun fetchAnnouncements(sinceSec: Long = 0L): AnnouncementsFetchOutcome
}

/**
 * DEVICE-API (LOW-6 §6, `server/org/server.mjs`): the `/device/v1` client — enroll, post frames,
 * read the active feed, and poll signed organizer announcements.
 *
 * Four invariants, all enforced in this class rather than at the call sites:
 *
 *  1. **Never blocks BLE.** Every method is a bounded-socket call that returns a classification; the
 *     caller runs it on its own worker executor, and nothing here touches a BLE thread, a GATT
 *     callback or a lock the transport holds.
 *  2. **Never throws.** DNS failure, TLS failure, timeout, a dead socket and a malformed body all come
 *     back as [FramePostOutcome.Retryable] / [ActiveFetchOutcome.Failed] /
 *     [AnnouncementsFetchOutcome.Failed] / `null`, never as an exception.
 *  3. **HTTPS only.** The origin comes from [UplinkConfig] (`BuildConfig.UPLINK_BASE_URL`); a build
 *     whose value is not a bare `https://` origin yields [configured] = false and no socket is ever
 *     opened.
 *  4. **401 re-enrolls once, never in a loop.** The bearer IS the install pubkey (the server mints no
 *     opaque credential), so a 401 means "this install is not enrolled here". One 401 triggers at most
 *     one enrollment and one retry of the same request; a second 401 gives up. Enrollments are also
 *     rate-limited by [minEnrollIntervalSec] so a server that keeps refusing cannot be hammered.
 */
class DeviceApiClient(
    baseUrl: String = UplinkConfig.baseUrl,
    private val seedProvider: () -> ByteArray,
    private val transport: DeviceApiTransport = HttpDeviceApiTransport(),
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    /** Minimum seconds between two enrollment attempts, so a refusing server is never looped on. */
    private val minEnrollIntervalSec: Long = DEFAULT_MIN_ENROLL_INTERVAL_SEC,
) : ReportSyncService, AnnouncementsFetcher {

    private val base: String? = UplinkConfig.resolve(baseUrl)

    /** False when this build has no usable HTTPS origin: every call short-circuits, no socket opens. */
    override val configured: Boolean get() = base != null

    private val enrollLock = Any()
    private var lastEnrollAttemptAtSec: Long? = null

    /** Set only by the 401 path, so the once-per-window bound applies to re-enrollments specifically. */
    private var lastForcedEnrollAtSec: Long? = null

    @Volatile
    private var enrolled: Boolean = false

    /** True once an enrollment has succeeded in this process (a 401 clears it). */
    val isEnrolled: Boolean get() = enrolled

    /** Bearer = this install's pubkey hex (what `authDevice` looks up in `devices`). */
    fun installPubkeyHex(): String = Ed25519Crypto.publicKeyFromSeed(seedProvider()).toLowerHex()

    /** This install's `src_id`, i.e. `SHA-256(install_pubkey)[0..8]` — the server's ownership key. */
    fun installSrcIdHex(): String =
        Ed25519Crypto.orgSrcId(Ed25519Crypto.publicKeyFromSeed(seedProvider())).toHex()

    /**
     * Enrolls once in this process if not yet enrolled. Returns true if enrolled after the call.
     */
    fun ensureEnrolled(): Boolean {
        if (enrolled) return true
        return enroll(force = false) != null
    }

    /**
     * `POST /device/v1/enroll`, signing the RULED 56-byte timed preimage
     * `"linkup-org-enroll-v1" || ts(u32 BE) || pubkey`.
     *
     * Idempotent per install key on the server (`ON CONFLICT(install_pk) DO UPDATE`), so re-enrolling is
     * harmless. Returns the parsed `201`, or null for any refusal (`ts_out_of_range`, `bad_signature`,
     * `invalid_install_pubkey`, `rate_limited`) or transport failure.
     *
     * [force] is the "the server just 401'd us" path; it still honours [minEnrollIntervalSec] unless the
     * previous attempt is older than that window, so a burst of 401s cannot become an enrollment loop.
     */
    fun enroll(force: Boolean = false): DeviceEnrollResponse? {
        val root = base ?: return null
        val seed = seedProvider()
        val pubkey = Ed25519Crypto.publicKeyFromSeed(seed)
        val ts = clockSec()
        synchronized(enrollLock) {
            val now = clockSec()
            if (force) {
                // A 401-driven re-enrollment is allowed even right after a success (the server may have
                // lost the row), but never twice inside the window: that is the "not in a loop" rule.
                val lastForced = lastForcedEnrollAtSec
                if (lastForced != null && abs(now - lastForced) < minEnrollIntervalSec) return null
                lastForcedEnrollAtSec = now
            } else {
                val last = lastEnrollAttemptAtSec
                if (last != null && abs(now - last) < minEnrollIntervalSec) return null
            }
            lastEnrollAttemptAtSec = now
        }
        val preimage = DeviceEnrollment.timedSignedBytes(ts, pubkey)
        val sig = Ed25519Crypto.sign(seed, preimage)
        val body = DeviceEnrollRequest(
            installPubkeyHex = pubkey.toLowerHex(),
            tsSec = ts,
            sigHex = sig.toLowerHex(),
        ).toJson().toString()
        val result = transport.send(
            method = "POST",
            url = root + DeviceApiPaths.ENROLL,
            bearer = null,
            jsonBody = body,
        )
        if (result.status != 201) {
            enrolled = false
            return null
        }
        val parsed = DeviceEnrollResponse.parse(result.body) ?: return null
        enrolled = parsed.enrolled && parsed.bearerIsInstallPubkey
        return parsed
    }

    /** The bearer this client sends: the install pubkey hex. Never an opaque credential. */
    fun bearer(): String = installPubkeyHex()

    /**
     * `POST /device/v1/frames` with the LOW-6 REPORT/VOTE frame the phone already built for BLE.
     */
    fun postFrameDetailed(frame: ByteArray): FramePostOutcome = postFrameHex(frame.toLowerHex())

    fun postFrameHex(frameHex: String): FramePostOutcome {
        val root = base ?: return FramePostOutcome.Retryable(httpStatus = 0, error = "not_configured")
        val body = JSONObject().put("frame", frameHex).toString()
        var result = sendFrame(root, body)
        if (result.status == 401) {
            enrolled = false
            val renewed = enroll(force = true) != null
            if (!renewed) return FramePostOutcome.Unauthorized
            result = sendFrame(root, body)
            if (result.status == 401) {
                enrolled = false
                return FramePostOutcome.Unauthorized
            }
        }
        return classifyFramePost(result)
    }

    /**
     * `GET /device/v1/reports/active?since=<unix>`: the server's exact state plus the frames it holds.
     */
    fun fetchActiveDetailed(sinceUnixSec: Long): ActiveFetchOutcome {
        val root = base ?: return ActiveFetchOutcome.Failed(httpStatus = 0, error = "not_configured")
        val url = root + DeviceApiPaths.reportsActiveSince(sinceUnixSec)
        var result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
        if (result.status == 401) {
            enrolled = false
            if (enroll(force = true) == null) return ActiveFetchOutcome.Unauthorized
            result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
            if (result.status == 401) {
                enrolled = false
                return ActiveFetchOutcome.Unauthorized
            }
        }
        if (result.status != 200) {
            return ActiveFetchOutcome.Failed(result.status, DeviceApiJson.errorCode(result.body))
        }
        val parsed = DeviceApiJson.readActiveReports(result.body)
            ?: return ActiveFetchOutcome.Failed(result.status, "malformed_body")
        return ActiveFetchOutcome.Ok(parsed)
    }

    private fun sendFrame(root: String, body: String): DeviceApiHttpResult =
        transport.send("POST", root + DeviceApiPaths.FRAMES, bearer = bearer(), jsonBody = body)

    /**
     * `GET /device/v1/announcements?since=<unix>`: signed organizer announcements from the desk.
     *
     * Short-circuits to `Failed("unconfigured")` if `!configured`. Enrolls once via [ensureEnrolled]
     * if not yet enrolled. On `401`, clears `enrolled`, re-enrolls once via `enroll(force = true)`,
     * and retries `GET` once; a second `401` returns [AnnouncementsFetchOutcome.Unauthorized].
     * Never throws and never blocks BLE.
     */
    override fun fetchAnnouncements(sinceSec: Long): AnnouncementsFetchOutcome {
        val root = base ?: return AnnouncementsFetchOutcome.Failed(reason = "unconfigured")
        val preEnrollFailed = if (!enrolled) {
            !ensureEnrolled()
        } else {
            false
        }
        val url = root + DeviceApiPaths.announcementsSince(sinceSec)
        var result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
        if (result.status == 401) {
            enrolled = false
            if (preEnrollFailed) {
                return AnnouncementsFetchOutcome.Unauthorized
            }
            if (enroll(force = true) == null) return AnnouncementsFetchOutcome.Unauthorized
            result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
            if (result.status == 401) {
                enrolled = false
                return AnnouncementsFetchOutcome.Unauthorized
            }
        }
        if (result.status != 200) {
            val reason = DeviceApiJson.errorCode(result.body)
                ?: if (result.status <= 0) "transport_error" else "http_${result.status}"
            return AnnouncementsFetchOutcome.Failed(reason = reason, httpStatus = result.status)
        }
        val parsed = DeviceApiJson.readAnnouncements(result.body)
            ?: return AnnouncementsFetchOutcome.Failed(reason = "malformed_body", httpStatus = result.status)
        return AnnouncementsFetchOutcome.Ok(parsed)
    }

    private fun classifyFramePost(result: DeviceApiHttpResult): FramePostOutcome {
        val error = DeviceApiJson.errorCode(result.body)
        val reason = runCatching { JSONObject(result.body).optString("reason", "") }
            .getOrNull()?.takeIf { it.isNotEmpty() }
        val msgId = runCatching { JSONObject(result.body).optString("msg_id", "") }
            .getOrNull()?.takeIf { it.isNotEmpty() }
        if (result.status == 200) {
            val accepted = DeviceApiJson.readFrameAccepted(result.body)
                ?: return FramePostOutcome.Retryable(result.status, error = "malformed_body")
            return FramePostOutcome.Accepted(accepted)
        }
        return when (result.status) {
            401 -> FramePostOutcome.Unauthorized
            0, 408, 500, 502, 503, 504 -> FramePostOutcome.Retryable(result.status, error, reason)
            429 -> FramePostOutcome.Retryable(result.status, error, reason)
            else -> FramePostOutcome.Rejected(
                httpStatus = result.status,
                error = error ?: "unknown",
                reason = reason,
                msgId = msgId,
            )
        }
    }

    // --- ReportSyncService (LOW-6 §6 interface kept honest) --------------------------------------

    override fun postFrame(frame: ByteArray): PostFrameResponse = when (val outcome = postFrameDetailed(frame)) {
        is FramePostOutcome.Accepted -> PostFrameResponse(accepted = true, msgId = outcome.response.msgId)
        is FramePostOutcome.Rejected -> PostFrameResponse(
            accepted = false,
            msgId = outcome.msgId,
            reason = outcome.error,
        )
        is FramePostOutcome.Retryable -> PostFrameResponse(
            accepted = false,
            msgId = null,
            reason = outcome.error ?: "retryable",
        )
        FramePostOutcome.Unauthorized -> PostFrameResponse(accepted = false, msgId = null, reason = "unauthorized")
    }

    override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse = when (val outcome = fetchActiveDetailed(sinceUnixSec)) {
        is ActiveFetchOutcome.Ok -> outcome.response
        else -> ActiveReportsResponse(serverTime = 0L, reports = emptyList(), frames = emptyList())
    }

    companion object {
        /** Short enough to stay invisible to the user, long enough for a slow mobile network. */
        const val DEFAULT_TIMEOUT_MS = 5_000

        /** The enrollment floor between attempts; the server's own enroll limit is 10/hour/install. */
        const val DEFAULT_MIN_ENROLL_INTERVAL_SEC = 30L
    }
}

/** One HTTP exchange. [status] <= 0 means "the request never produced a status" (offline, TLS, timeout). */
data class DeviceApiHttpResult(val status: Int, val body: String)

/**
 * The single seam this client needs, so tests drive the exact JSON the server sends without a socket,
 * and the ship path uses [HttpDeviceApiTransport].
 */
interface DeviceApiTransport {
    fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult
}

/**
 * `HttpURLConnection` transport. Never throws and never retries: one bounded request, one answer.
 */
class HttpDeviceApiTransport(
    private val timeoutMs: Int = DeviceApiClient.DEFAULT_TIMEOUT_MS,
) : DeviceApiTransport {

    override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
        return try {
            val conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = method
                connectTimeout = timeoutMs
                readTimeout = timeoutMs
                useCaches = false
                instanceFollowRedirects = false
                setRequestProperty("Accept", "application/json")
                if (bearer != null) setRequestProperty("Authorization", "Bearer $bearer")
                if (jsonBody != null) {
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json; charset=utf-8")
                }
            }
            try {
                if (jsonBody != null) {
                    conn.outputStream.use { it.write(jsonBody.toByteArray(Charsets.UTF_8)) }
                }
                val status = conn.responseCode
                val stream = if (status in 200..299) conn.inputStream else conn.errorStream
                val body = stream?.bufferedReader(Charsets.UTF_8)?.use { it.readText() }.orEmpty()
                DeviceApiHttpResult(status, body)
            } finally {
                conn.disconnect()
            }
        } catch (_: Exception) {
            DeviceApiHttpResult(0, "")
        }
    }
}
