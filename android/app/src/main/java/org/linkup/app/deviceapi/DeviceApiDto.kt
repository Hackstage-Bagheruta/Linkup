package org.linkup.app.deviceapi

import org.json.JSONArray
import org.json.JSONObject
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.ReportStatus
import org.linkup.app.protocol.ServerReportItem
import org.linkup.app.protocol.hexToBytes

/**
 * DEVICE-API (LOW-6 §6 + `server/org/server.mjs`): the `/device/v1` wire shapes, mirrored **verbatim**
 * from the route handlers in `server/org/server.mjs` and the DTO builder `activeReportDto` in
 * `server/org/reports.mjs`.
 *
 * Nothing here is designed on the client. Every field name, status code and error word below is read
 * off the server source, so a shape mismatch is a bug on one side only, never a negotiation:
 *
 * | route                          | method | request                          | answer |
 * |--------------------------------|--------|----------------------------------|--------|
 * | `/device/v1/enroll`            | POST   | `{install_pubkey, ts, sig}`      | `201 {enrolled, install_pubkey, device_token, token_kind}` |
 * | `/device/v1/frames`            | POST   | `{frame}`                        | `200 {accepted, msg_id, duplicate?}` / `{accepted, msg_id, yes, no, status, counted?}` / `{accepted, msg_id, pending:true}` |
 * | `/device/v1/reports/active`    | GET    | `?since=<unix>`                  | `200 {server_time, reports[], frames[]}` |
 *
 * Error bodies: `{error}` — with `{error, reason}` only where the two differ (a hex/length rejection
 * carries the decoder's word as `reason`) — plus the 403/409 variants that add `msg_id`.
 *
 * The report list is `org.linkup.app.protocol.ServerReportItem` (already the frozen LOW-6 §6 shape:
 * `report_id, category, lat, lon` (6-decimal STRINGS), `created_at, expires_at, yes, no, status`) and
 * `ActiveReportsResponse`. They are reused, not re-declared, so the phone has ONE definition of the
 * report DTO.
 *
 * Reports are category 0..9, GPS at 1e-6 inside a venue bbox, no free text, no severity, no note and
 * no photo: there is no field for any of those anywhere in this file, because the server has none.
 */

/** The four `device/v1` paths, spelled exactly as the server's route table spells them. */
object DeviceApiPaths {
    const val ENROLL = "/device/v1/enroll"
    const val FRAMES = "/device/v1/frames"
    const val REPORTS_ACTIVE = "/device/v1/reports/active"
    const val ANNOUNCEMENTS = "/device/v1/announcements"

    /**
     * ANNOUNCE-KEY-FETCH: the desk's **public** organizer key(s). The only `/org/v1` read this client
     * makes that needs no desk session, because a public key is public by design (see
     * `OrgKeysFetcher` for the body shape and the trust rules).
     */
    const val ORG_KEYS = "/org/v1/keys"

    fun reportsActiveSince(sinceSec: Long): String = "$REPORTS_ACTIVE?since=${sinceSec.coerceAtLeast(0L)}"

    fun announcementsSince(sinceSec: Long): String = "$ANNOUNCEMENTS?since=${sinceSec.coerceAtLeast(0L)}"
}

/**
 * RULED enrollment preimage (spec v1.3 §5.0, `server/org/server.mjs#enrollTimedSignedBytes`):
 * `"linkup-org-enroll-v1"`(20 ASCII) || `ts` (u32 BE) || `install_pubkey`(32) = **56 bytes**.
 *
 * The server also still verifies the 55-byte v1.2 bridge (`"linkup-device-enroll-v1" || pubkey`) when
 * the body carries no `ts`; this client sends the RULED timed form, which is what the deployment
 * validates first and what keeps `ts_out_of_range` a meaningful diagnostic.
 */
object DeviceEnrollment {
    const val TIMED_DOMAIN = "linkup-org-enroll-v1"

    /** 20 ASCII + 4 + 32. Mirrors `ORG_CONSTANTS.enrollTimedPreimageBytes`. */
    const val TIMED_PREIMAGE_BYTES = 56

    const val PUBLIC_KEY_BYTES = 32
    const val SIGNATURE_BYTES = 64
    const val PUBLIC_KEY_HEX_LEN = 64
    const val SIGNATURE_HEX_LEN = 128

    /** The exact bytes to sign. `ts` is masked to u32 the way the server writes it (`ts >>> 0`). */
    fun timedSignedBytes(tsSec: Long, pubkey32: ByteArray): ByteArray {
        require(pubkey32.size == PUBLIC_KEY_BYTES) { "install_pubkey must be 32 bytes" }
        val head = TIMED_DOMAIN.toByteArray(Charsets.US_ASCII)
        val out = ByteArray(TIMED_PREIMAGE_BYTES)
        head.copyInto(out, 0)
        val ts = tsSec and 0xffffffffL
        out[head.size] = ((ts ushr 24) and 0xff).toByte()
        out[head.size + 1] = ((ts ushr 16) and 0xff).toByte()
        out[head.size + 2] = ((ts ushr 8) and 0xff).toByte()
        out[head.size + 3] = (ts and 0xff).toByte()
        pubkey32.copyInto(out, head.size + 4)
        return out
    }
}

/** `POST /device/v1/enroll` body. `ts` is present, so the server validates the RULED 56-byte form. */
data class DeviceEnrollRequest(
    val installPubkeyHex: String,
    val tsSec: Long,
    val sigHex: String,
) {
    fun toJson(): JSONObject = JSONObject()
        .put("install_pubkey", installPubkeyHex)
        .put("ts", tsSec)
        .put("sig", sigHex)
}

/**
 * `201` body of `POST /device/v1/enroll`. The bearer IS [installPubkeyHex]: the server mints no opaque
 * secret, so nothing expires and no phone can be 401'd mid-event. [tokenKind] says so out loud
 * (`install_pubkey`). There is deliberately no `token` field on the wire and none here.
 */
data class DeviceEnrollResponse(
    val enrolled: Boolean,
    val installPubkeyHex: String,
    val deviceTokenHex: String,
    val tokenKind: String,
) {
    /** True when the server's bearer is the install pubkey (the only kind this client sends). */
    val bearerIsInstallPubkey: Boolean get() = tokenKind == "install_pubkey" && deviceTokenHex == installPubkeyHex

    companion object {
        fun parse(body: String): DeviceEnrollResponse? = runCatching {
            val obj = JSONObject(body)
            val pk = obj.getString("install_pubkey")
            if (pk.length != DeviceEnrollment.PUBLIC_KEY_HEX_LEN) return null
            DeviceEnrollResponse(
                enrolled = obj.optBoolean("enrolled", false),
                installPubkeyHex = pk.lowercase(),
                // `device_token` carries the same pubkey under the historical key name.
                deviceTokenHex = obj.optString("device_token", pk).lowercase(),
                tokenKind = obj.optString("token_kind", ""),
            )
        }.getOrNull()
    }
}

/**
 * A `200 {accepted: true, …}` answer to `POST /device/v1/frames`.
 *
 * The body differs by frame kind (all of it read off the handler, nothing invented):
 *  - REPORT → `msg_id` + `duplicate` (re-posting the same REPORT is an idempotent accept, never a 409);
 *  - VOTE whose report is not known yet → `msg_id` + `pending: true`;
 *  - VOTE against a known report → `msg_id` + `yes` + `no` + `status` (+ `counted`).
 */
data class DeviceFrameAccepted(
    val msgId: String,
    val duplicate: Boolean = false,
    val pending: Boolean = false,
    val yes: Int? = null,
    val no: Int? = null,
    val status: String? = null,
    val counted: Boolean? = null,
)

/** A refused `POST /device/v1/frames`: the server's own `error` word, and `reason` when it differs. */
data class DeviceFrameRejection(
    val httpStatus: Int,
    val error: String,
    val reason: String? = null,
    val msgId: String? = null,
)

/**
 * What one frame post did, classified for the offline-first queue (LOW-6 §6, "clients queue frames
 * offline and retry"). The split is the retry contract:
 *
 *  - [Accepted] — done, drop the frame.
 *  - [Rejected] — **terminal**. The server decoded the exact bytes and refused them (`signature`,
 *    `out_of_bounds`, `category`, `ttl`, …, or a 403/409 lifecycle verdict such as `own_report`,
 *    `already_resolved`, `expired`, `frame_not_owned`, `resolve_not_allowed`). Re-posting cannot
 *    change the answer, so the queue must not keep retrying it forever.
 *  - [Retryable] — `429 rate_limited` / `503` / transport failure: the same bytes may be accepted
 *    later, so the frame stays queued with backoff.
 *  - [Unauthorized] — `401 unauthorized`: this install is not (or no longer) enrolled. The client
 *    re-enrolls **once** and retries once; the queue never loops on it.
 */
sealed class FramePostOutcome {
    data class Accepted(val response: DeviceFrameAccepted) : FramePostOutcome()
    data class Rejected(
        val httpStatus: Int,
        val error: String,
        val reason: String? = null,
        val msgId: String? = null,
    ) : FramePostOutcome()
    data class Retryable(
        val httpStatus: Int,
        val error: String? = null,
        val reason: String? = null,
    ) : FramePostOutcome()
    data object Unauthorized : FramePostOutcome()
}

/** `GET /device/v1/reports/active` outcome. */
sealed class ActiveFetchOutcome {
    data class Ok(val response: ActiveReportsResponse) : ActiveFetchOutcome()
    data class Failed(val httpStatus: Int, val error: String? = null) : ActiveFetchOutcome()
    data object Unauthorized : ActiveFetchOutcome()
}

/**
 * One row of `GET /device/v1/announcements` (`server/org/server.mjs`, spec v2 §5.3).
 *
 * Only [frameHex] carries content the phone may show: it is the same organizer-signed BCAST frame the
 * BLE path delivers, so it is re-verified against the organizer key table and deduped by `msg_id`
 * exactly like a radio copy. The plain [title]/[body] strings are the desk's own copy of what it signed
 * and are kept for diagnostics only — the app never renders unverified server text.
 */
data class DeviceAnnouncement(
    val msgIdHex: String,
    val kind: String,
    val keyId: Int,
    val createdAtSec: Long,
    val expiresAtSec: Long,
    val title: String,
    val body: String,
    /**
     * Desk ordering, `0..2` in the server's own rows (`announce.mjs` `validatePriority` returns an
     * integer, never a word) and null when the field is absent. Diagnostic only: it never enters the
     * signed frame, so the phone cannot verify it and must not order anything by it.
     */
    val priority: Int?,
    val frameHex: String,
)

/** `200` body of `GET /device/v1/announcements`: the server's clock plus the newest 20 announcements. */
data class DeviceAnnouncementsResponse(
    val serverTime: Long,
    val announcements: List<DeviceAnnouncement>,
)

/** `GET /device/v1/announcements` outcome. */
sealed class AnnouncementsFetchOutcome {
    data class Ok(val response: DeviceAnnouncementsResponse) : AnnouncementsFetchOutcome()
    data class Failed(val httpStatus: Int, val error: String? = null) : AnnouncementsFetchOutcome()
    data object Unauthorized : AnnouncementsFetchOutcome()
}

/** Shared JSON reading of the `/device/v1` error bodies. Returns null when the body is not an object. */
internal object DeviceApiJson {

    fun errorCode(body: String): String? = runCatching { JSONObject(body).optString("error", "") }
        .getOrNull()?.takeIf { it.isNotEmpty() }

    /** `200` body of `POST /device/v1/frames`, or null when the body is not an accept. */
    fun readFrameAccepted(body: String): DeviceFrameAccepted? = runCatching {
        val obj = JSONObject(body)
        if (!obj.optBoolean("accepted", false)) return null
        DeviceFrameAccepted(
            msgId = obj.optString("msg_id", ""),
            duplicate = obj.optBoolean("duplicate", false),
            pending = obj.optBoolean("pending", false),
            yes = if (obj.has("yes")) obj.optInt("yes") else null,
            no = if (obj.has("no")) obj.optInt("no") else null,
            status = obj.optString("status", "").takeIf { it.isNotEmpty() },
            counted = if (obj.has("counted")) obj.optBoolean("counted") else null,
        )
    }.getOrNull()

    /**
     * `200` body of `GET /device/v1/reports/active`.
     *
     * `lat`/`lon` are the server's own 6-decimal STRINGS (`e6ToDegString`, "the wire is already 1e-6;
     * never re-round further"), so they are carried through as strings and never re-formatted here.
     */
    fun readActiveReports(body: String): ActiveReportsResponse? = runCatching {
        val obj = JSONObject(body)
        if (!obj.has("server_time")) return null
        val reportsArr = obj.optJSONArray("reports") ?: JSONArray()
        val reports = ArrayList<ServerReportItem>(reportsArr.length())
        for (i in 0 until reportsArr.length()) {
            val r = reportsArr.getJSONObject(i)
            val status = r.getString("status")
            // The device route's `status` is the LOW-6 lifecycle word, one of the four below.
            if (ReportStatus.entries.none { it.wireName == status }) return null
            reports.add(
                ServerReportItem(
                    reportId = r.getString("report_id"),
                    category = r.getInt("category"),
                    lat = r.getString("lat"),
                    lon = r.getString("lon"),
                    createdAt = r.getLong("created_at"),
                    expiresAt = r.getLong("expires_at"),
                    yes = r.getInt("yes"),
                    no = r.getInt("no"),
                    status = status,
                )
            )
        }
        val framesArr = obj.optJSONArray("frames") ?: JSONArray()
        val frames = ArrayList<ByteArray>(framesArr.length())
        for (i in 0 until framesArr.length()) {
            // A frame the server holds is hex of a signed BCAST. One unusable entry is skipped rather
            // than poisoning the whole feed: the reports[] list above is the contract, frames[] is the
            // convergence extra, and a frame is re-verified by the LOW-6 decoder before it is applied.
            val bytes = runCatching { framesArr.getString(i).hexToBytes() }.getOrNull()
            if (bytes != null && bytes.isNotEmpty()) frames.add(bytes)
        }
        ActiveReportsResponse(serverTime = obj.getLong("server_time"), reports = reports, frames = frames)
    }.getOrNull()

    /**
     * `200` body of `GET /device/v1/announcements`.
     *
     * `audience` and `signed_frame_b64` are on the wire but deliberately not carried into the DTO: the
     * audience a phone honours is the one inside the signed frame, and base64 is just a second encoding
     * of [DeviceAnnouncement.frameHex]. An entry without a usable hex frame is skipped — there is
     * nothing a phone could verify or show.
     */
    fun readAnnouncements(body: String): DeviceAnnouncementsResponse? = runCatching {
        val obj = JSONObject(body)
        val arr = obj.optJSONArray("announcements") ?: JSONArray()
        val out = ArrayList<DeviceAnnouncement>(arr.length())
        for (i in 0 until arr.length()) {
            val a = arr.getJSONObject(i)
            val frameHex = a.optString("frame_hex", "")
            if (frameHex.length < 2 || frameHex.length % 2 != 0) continue
            if (runCatching { frameHex.hexToBytes() }.isFailure) continue
            out.add(
                DeviceAnnouncement(
                    msgIdHex = a.optString("msg_id", a.optString("id", "")),
                    kind = a.optString("kind", ""),
                    keyId = a.optInt("key_id", 0),
                    createdAtSec = a.optLong("created_at", 0L),
                    expiresAtSec = a.optLong("expires_ts", 0L),
                    title = a.optString("title", ""),
                    body = a.optString("body", ""),
                    priority = if (a.has("priority") && !a.isNull("priority")) a.optInt("priority", 0) else null,
                    frameHex = frameHex.lowercase(),
                )
            )
        }
        // §5.3 pins `server_time`, but the deployed server is documented to omit it on this route
        // (docs/ops/ORGANIZER-PLATFORM-CONFORMANCE.md §8.3) and it is cosmetic here: the per-row
        // `created_at`/`expires_ts` are what the phone needs. Treating a missing clock as fatal would
        // throw away announcements that are perfectly verifiable, so it degrades to 0 instead.
        DeviceAnnouncementsResponse(serverTime = obj.optLong("server_time", 0L), announcements = out)
    }.getOrNull()
}
