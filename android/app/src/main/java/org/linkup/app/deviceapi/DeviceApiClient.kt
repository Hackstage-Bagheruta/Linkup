package org.linkup.app.deviceapi

import org.json.JSONObject
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.ReportSyncService
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.PostFrameResponse
import org.linkup.app.protocol.toLowerHex
import org.linkup.app.uplink.UplinkConfig
import java.net.HttpURLConnection
import java.net.URL

/**
 * DEVICE-API (LOW-6 §6, `server/org/server.mjs`): the `/device/v1` client — enroll, post frames,
 * read the active feed.
 *
 * This is the "client half" described in the diagnosis: until now the Android app spoke only HEAT v1
 * (`POST /crowd` + `GET /heatmap`) and carried the LOW-6 §6 interface with a mock, so a phone report
 * could never reach the desk. Everything below is read off the live route handlers, not designed here.
 *
 * Four invariants, all enforced in this class rather than at the call sites:
 *
 *  1. **Never blocks BLE.** Every method is a bounded-socket call ([timeoutMs]) that returns a
 *     classification; the caller runs it on its own worker executor, and nothing here touches a BLE
 *     thread, a GATT callback or a lock the transport holds.
 *  2. **Never throws.** DNS failure, TLS failure, timeout, a dead socket and a malformed body all come
 *     back as [FramePostOutcome.Retryable] / [ActiveFetchOutcome.Failed] / `null`, never as an exception.
 *  3. **HTTPS only.** The origin comes from [UplinkConfig] (`BuildConfig.UPLINK_BASE_URL`); a build whose
 *     value is not a bare `https://` origin yields [configured] = false and no socket is ever opened.
 *  4. **401 re-enrolls once, never in a loop.** The bearer IS the install pubkey (the server mints no
 *     opaque credential), so a 401 means "this install is not enrolled here". One 401 triggers at most
 *     one enrollment and one retry of the same request; a second 401 gives up. Enrollments are also
 *     rate-limited by [minEnrollIntervalSec] so a server that keeps refusing cannot be hammered.
 *
 * The identity is the LOW-6 §5 **anonymous report key** (one per install, separate from `user_id`, the
 * LOW-2 `ik` and the location `pk`): the server binds a frame to the install that enrolled
 * (`src_id == SHA-256(install_pubkey)[0..8]`), so signing REPORT/VOTE with that same key is what makes
 * a phone's own report postable. No name, no coordinates beyond the report payload and no device
 * identifiers are added by this class.
 */
class DeviceApiClient(
    baseUrl: String = UplinkConfig.baseUrl,
    private val seedProvider: () -> ByteArray,
    private val transport: DeviceApiTransport = HttpDeviceApiTransport(),
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    /** Minimum seconds between two enrollment attempts, so a refusing server is never looped on. */
    private val minEnrollIntervalSec: Long = DEFAULT_MIN_ENROLL_INTERVAL_SEC,
) : ReportSyncService {

    private val base: String? = UplinkConfig.resolve(baseUrl)

    /** False when this build has no usable HTTPS origin: every call short-circuits, no socket opens. */
    val configured: Boolean get() = base != null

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
                if (lastForced != null && now - lastForced < minEnrollIntervalSec) return null
                lastForcedEnrollAtSec = now
            } else {
                val last = lastEnrollAttemptAtSec
                if (last != null && now - last < minEnrollIntervalSec) return null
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
     *
     * The same signed bytes go over the air and over HTTPS, so nothing is re-signed and nothing is
     * re-encoded: `{"frame": "<hex of the signed BCAST frame>"}`.
     */
    fun postFrameDetailed(frame: ByteArray): FramePostOutcome = postFrameHex(frame.toLowerHex())

    fun postFrameHex(frameHex: String): FramePostOutcome {
        val root = base ?: return FramePostOutcome.Retryable(httpStatus = 0, error = "not_configured")
        val body = JSONObject().put("frame", frameHex).toString()
        var result = sendFrame(root, body)
        if (result.status == 401) {
            // ONE enrollment, ONE retry. If the retry is still 401 the answer stays Unauthorized and the
            // caller stops; `enroll()`'s own interval guard keeps even this from looping.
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
     *
     * Same one-shot 401 recovery as [postFrameHex].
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
     * `GET /device/v1/announcements?since=<unix>`: the organizer announcements the server holds, newest
     * first, as signed frames. Same one-shot 401 recovery as the other two authenticated routes, and the
     * same rule for the body: a malformed answer is a failure, never a crash.
     */
    fun fetchAnnouncementsDetailed(sinceUnixSec: Long): AnnouncementsFetchOutcome {
        val root = base ?: return AnnouncementsFetchOutcome.Failed(httpStatus = 0, error = "not_configured")
        val url = root + DeviceApiPaths.announcementsSince(sinceUnixSec)
        var result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
        if (result.status == 401) {
            enrolled = false
            if (enroll(force = true) == null) return AnnouncementsFetchOutcome.Unauthorized
            result = transport.send("GET", url, bearer = bearer(), jsonBody = null)
            if (result.status == 401) {
                enrolled = false
                return AnnouncementsFetchOutcome.Unauthorized
            }
        }
        if (result.status != 200) {
            return AnnouncementsFetchOutcome.Failed(result.status, DeviceApiJson.errorCode(result.body))
        }
        val parsed = DeviceApiJson.readAnnouncements(result.body)
            ?: return AnnouncementsFetchOutcome.Failed(result.status, "malformed_body")
        return AnnouncementsFetchOutcome.Ok(parsed)
    }

    /**
     * The seam [AnnouncementPollCoordinator] polls through: same route, same one-shot 401 recovery, same
     * verified-only body as [fetchAnnouncementsDetailed], named for the caller that owns the cursor.
     */
    fun fetchAnnouncements(sinceUnixSec: Long): AnnouncementsFetchOutcome =
        fetchAnnouncementsDetailed(sinceUnixSec)

    /**
     * The retry contract. Anything the decoder or the lifecycle refuses is TERMINAL: the server answered
     * about these exact bytes, so re-posting cannot change the verdict and the queue must drop the frame
     * instead of retrying it forever. `429 rate_limited` / `pending_limit`, 5xx and transport failures are
     * retryable. `401` is escalated to [FramePostOutcome.Unauthorized] by the caller path.
     */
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
            // Transport failure (status <= 0) or a server-side fault: the bytes may still be accepted.
            0, 408, 500, 502, 503, 504 -> FramePostOutcome.Retryable(result.status, error, reason)
            // The two documented anti-abuse ceilings, both temporary by construction.
            429 -> FramePostOutcome.Retryable(result.status, error, reason)
            // 400 (decoder verdict), 403 (frame_not_owned / resolve_not_allowed), 409 (own_report /
            // already_resolved / expired): terminal for these exact bytes.
            else -> FramePostOutcome.Rejected(
                httpStatus = result.status,
                error = error ?: "unknown",
                reason = reason,
                msgId = msgId,
            )
        }
    }

    // --- ReportSyncService (LOW-6 §6 interface kept honest) --------------------------------------

    /**
     * The §6 `postFrame` shape, mapped onto the real route. A refusal becomes `accepted = false` with the
     * server's own word as `reason`, which is exactly what the interface promises callers.
     */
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

    /**
     * The §6 `fetchActive` shape. Failures return an empty response at `serverTime = 0` rather than
     * throwing, because this interface is called from a background drain where a dead network is normal.
     * Callers that must distinguish a real empty feed from a failure use [fetchActiveDetailed].
     */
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
 *
 * A non-2xx body is still read, because `/device/v1` answers refusals with a JSON `error` word that the
 * queue classifies (terminal vs retryable). Reading it on the error stream is what keeps the
 * classification honest instead of guessing from the status code alone.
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
            // Offline, DNS, TLS, timeout, a proxy that never answers: one retryable verdict.
            DeviceApiHttpResult(0, "")
        }
    }
}
