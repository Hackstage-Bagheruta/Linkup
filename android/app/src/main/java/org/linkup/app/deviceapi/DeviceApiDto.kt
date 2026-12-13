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
 * | `/device/v1/announcements`     | GET    | `?since=<unix>`                  | `200 {server_time, announcements[]}` |
 *
 * Error bodies: `{error}` — with `{error, reason}` only where the two differ (a hex/length rejection
 * carries the decoder's word as `reason`) — plus the 403/409 variants that add `msg_id`.
 *
 * The report list is `org.linkup.app.protocol.ServerReportItem` (already the frozen LOW-6 §6 shape:
 * `report_id, category, lat, lon` (6-decimal STRINGS), `created_at, expires_at, yes, no, status`) and
 * `ActiveReportsResponse`. They are reused, not re-declared, so the phone has ONE definition of the
 * report DTO.
 */

/** The four `device/v1` paths, spelled exactly as the server's route table spells them. */
object DeviceApiPaths {
    const val ENROLL = "/device/v1/enroll"
    const val FRAMES = "/device/v1/frames"
    const val REPORTS_ACTIVE = "/device/v1/reports/active"
    const val ANNOUNCEMENTS = "/device/v1/announcements"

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
 * offline and retry").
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
 * One row of `GET /device/v1/announcements` (`server/org/server.mjs:1145-1163`, spec v2 §5.3).
 *
 * Only [frameHex] is authoritative: it carries the organizer-signed SPEC v1 `BCAST` frame verified
 * against `OrgKeyStore` and deduped by `msg_id` via `RelayEngine` identically to a BLE radio copy.
 * Plaintext JSON `title`/`body`/`priority` fields from the server are deliberately NOT parsed here so
 * unverified server text can never be rendered by the app.
 */
data class DeviceAnnouncementItem(
    val id: String,
    val kind: String,
    val keyId: Int,
    val createdAt: Long,
    val expiresTs: Long,
    val frameHex: String,
)

/**
 * `200` body of `GET /device/v1/announcements`: the server's clock (`server_time`) plus the newest
 * announcements. Malformed per-item `frame_hex` values are preserved on the item so the poll
 * coordinator accounts for them as rejected without failing valid sibling announcements.
 */
data class AnnouncementsFeedResponse(
    val serverTime: Long,
    val announcements: List<DeviceAnnouncementItem>,
) {
    companion object {
        fun parse(raw: String): AnnouncementsFeedResponse? = runCatching {
            val obj = JSONObject(raw)
            val rawServerTime = obj.opt("server_time")
            val serverTime: Long = when (rawServerTime) {
                is Long -> rawServerTime
                is Int -> rawServerTime.toLong()
                is Number -> {
                    val d = rawServerTime.toDouble()
                    if (!d.isFinite()) return null
                    d.toLong()
                }
                else -> return null
            }
            if (serverTime < 0L) return null
            val arr = obj.optJSONArray("announcements") ?: return null
            val items = ArrayList<DeviceAnnouncementItem>(arr.length())
            for (i in 0 until arr.length()) {
                val a = arr.optJSONObject(i)
                if (a == null) {
                    // Preserve a placeholder with empty frameHex so the coordinator accounts for it as rejected.
                    items.add(
                        DeviceAnnouncementItem(
                            id = "",
                            kind = "",
                            keyId = 0,
                            createdAt = 0L,
                            expiresTs = 0L,
                            frameHex = "",
                        )
                    )
                    continue
                }
                val rawFrameHex = if (a.isNull("frame_hex")) "" else a.optString("frame_hex", "")
                items.add(
                    DeviceAnnouncementItem(
                        id = a.optString("id", a.optString("msg_id", "")),
                        kind = a.optString("kind", ""),
                        keyId = a.optInt("key_id", 0),
                        createdAt = a.optLong("created_at", 0L),
                        expiresTs = a.optLong("expires_ts", 0L),
                        frameHex = rawFrameHex,
                    )
                )
            }
            AnnouncementsFeedResponse(serverTime = serverTime, announcements = items)
        }.getOrNull()
    }
}

/** `GET /device/v1/announcements` outcome. */
sealed class AnnouncementsFetchOutcome {
    data class Ok(val response: AnnouncementsFeedResponse) : AnnouncementsFetchOutcome()
    data object Unauthorized : AnnouncementsFetchOutcome()
    data class Failed(val reason: String, val httpStatus: Int = 0) : AnnouncementsFetchOutcome()
}

/** Shared JSON reading of the `/device/v1` bodies. Returns null when the body is malformed. */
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
            val bytes = runCatching { framesArr.getString(i).hexToBytes() }.getOrNull()
            if (bytes != null && bytes.isNotEmpty()) frames.add(bytes)
        }
        ActiveReportsResponse(serverTime = obj.getLong("server_time"), reports = reports, frames = frames)
    }.getOrNull()

    /** `200` body of `GET /device/v1/announcements`. */
    fun readAnnouncements(body: String): AnnouncementsFeedResponse? = AnnouncementsFeedResponse.parse(body)
}
