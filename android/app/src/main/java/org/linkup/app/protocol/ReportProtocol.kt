package org.linkup.app.protocol

import org.linkup.app.signal.GeoMath
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.floor

/**
 * LOW-6 (docs/spec/LOW-6.md + 41d63b1): Map issue reports over BLE (BCAST kinds 0x03/0x04/0x05)
 * + optional server sync interface (ships OFF, mock only).
 *
 * Pure Kotlin reference matching `core/reports/report.mjs` byte-for-byte.
 */
enum class ReportCategory(
    val code: Int,
    val id: String,
    val label: String,
    val iconGlyph: String,
    val threshold: Int,
    val ttlSec: Int,
) {
    OVERCROWDING(0, "overcrowding", "Overcrowding / dangerous crowd", "\uD83D\uDC65", 10, 1800),
    MEDICAL(1, "medical", "Medical emergency nearby", "\u2695", 3, 1800),
    FIGHT(2, "fight", "Fight / aggressive behavior", "\u26A0", 3, 1200),
    LOST_PERSON(3, "lost_person", "Lost child / lost person", "\uD83E\uDDED", 3, 3600),
    FIRE_SMOKE(4, "fire_smoke", "Fire / smoke", "\uD83D\uDD25", 3, 1800),
    BLOCKED_EXIT(5, "blocked_exit", "Blocked exit / path", "\uD83D\uDEAB", 10, 3600),
    TOILETS_UNUSABLE(6, "toilets_unusable", "Toilets unusable / out of service", "\uD83D\uDEBB", 25, 10800),
    NO_WATER(7, "no_water", "Out of water / water point not working", "\uD83D\uDCA7", 25, 10800),
    SPILL_FLOODING(8, "spill_flooding", "Spill / flooding / slippery ground", "\uD83C\uDF0A", 25, 7200),
    LONG_QUEUE(9, "long_queue", "Long queue (bar / food / entrance)", "\u23F3", 25, 1800);

    companion object {
        fun fromCode(code: Int): ReportCategory? = entries.firstOrNull { it.code == code }
    }
}

enum class ReportStatus(val wireName: String) {
    ACTIVE("active"),
    ESCALATED("escalated"),
    EXPIRED("expired"),
    RESOLVED("resolved");

    companion object {
        /** ORG-ANDROID (`4971d189`): the server speaks the same wire names as the BLE model (§5.2). */
        fun fromWire(value: String?): ReportStatus? = entries.firstOrNull { it.wireName == value }
    }
}

object ReportConstants {
    const val KIND_REPORT: Byte = BleSpec.BCAST_KIND_REPORT
    const val KIND_VOTE: Byte = BleSpec.BCAST_KIND_VOTE
    const val KIND_RESOLVE: Byte = BleSpec.BCAST_KIND_RESOLVE
    const val SELF_SIGNED_KEY_ID: Int = 0x00
    const val PAYLOAD_VERSION: Byte = 0x01
    const val REPORT_PAYLOAD_LEN: Int = 44
    const val VOTE_PAYLOAD_LEN: Int = 44
    const val RESOLVE_PAYLOAD_LEN: Int = 11
    const val MAX_HOPS: Int = 2
    const val RESOLVE_TTL_SEC: Int = 21_600
    const val MAX_VOTE_TTL_SEC: Int = 3_600

    // Inclusive festival bounds (MEET-1 §1 / LOW-6 §2.2 / SPEC_CHANGE #7415: venues.json selection_bbox)
    const val MIN_LAT: Double = 43.945
    const val MAX_LAT: Double = 43.985
    const val MIN_LON: Double = 28.610
    const val MAX_LON: Double = 28.665
    const val MIN_LAT_E6: Int = 43_945_000
    const val MAX_LAT_E6: Int = 43_985_000
    const val MIN_LON_E6: Int = 28_610_000
    const val MAX_LON_E6: Int = 28_665_000

    // Sala Halo selection_bbox from fixtures/map/venues.json
    const val HALO_MIN_LAT_E6: Int = 44_470_520
    const val HALO_MAX_LAT_E6: Int = 44_479_880
    const val HALO_MIN_LON_E6: Int = 26_062_339
    const val HALO_MAX_LON_E6: Int = 26_075_661

    data class VenueBoundsE6(
        val id: String,
        val minLatE6: Int,
        val maxLatE6: Int,
        val minLonE6: Int,
        val maxLonE6: Int,
    ) {
        fun contains(latE6: Int, lonE6: Int): Boolean =
            latE6 in minLatE6..maxLatE6 && lonE6 in minLonE6..maxLonE6
    }

    val VENUE_BOUNDS: List<VenueBoundsE6> = listOf(
        VenueBoundsE6("nibiru", MIN_LAT_E6, MAX_LAT_E6, MIN_LON_E6, MAX_LON_E6),
        VenueBoundsE6("halo", HALO_MIN_LAT_E6, HALO_MAX_LAT_E6, HALO_MIN_LON_E6, HALO_MAX_LON_E6),
    )

    const val RATE_LIMIT_REPORTS: Int = 3
    const val RATE_LIMIT_WINDOW_SEC: Long = 600L
    const val PROMPT_RADIUS_M: Double = 50.0
    const val FRESH_GPS_MAX_AGE_MS: Long = 120_000L
    const val EARTH_RADIUS_M: Double = 6_371_008.8
    const val MAX_PENDING_VOTES: Int = 1024
}

sealed class DecodedReportEvent {
    abstract val kindName: String
    abstract val msgId: String
    abstract val createdAt: Long
    abstract val ttlSec: Int
    abstract val srcId: String
    abstract val hopCount: Int

    data class Report(
        override val msgId: String,
        override val createdAt: Long,
        override val ttlSec: Int,
        override val srcId: String,
        override val hopCount: Int,
        val category: ReportCategory,
        val latE6: Int,
        val lonE6: Int,
    ) : DecodedReportEvent() {
        override val kindName: String = "report"
        val lat: Double get() = latE6 / 1_000_000.0
        val lon: Double get() = lonE6 / 1_000_000.0
    }

    data class Vote(
        override val msgId: String,
        override val createdAt: Long,
        override val ttlSec: Int,
        override val srcId: String,
        override val hopCount: Int,
        val yes: Boolean,
        val reportId: String,
    ) : DecodedReportEvent() {
        override val kindName: String = "vote"
    }

    data class Resolve(
        override val msgId: String,
        override val createdAt: Long,
        override val ttlSec: Int,
        override val srcId: String,
        override val hopCount: Int,
        val keyId: Int,
        val reportId: String,
    ) : DecodedReportEvent() {
        override val kindName: String = "resolve"
    }
}

sealed class ReportDecodeResult {
    data class Ok(val event: DecodedReportEvent) : ReportDecodeResult()
    data class Error(val reason: String) : ReportDecodeResult()
}

data class ReportStateSummary(
    val yes: Int,
    val no: Int,
    val status: ReportStatus,
)

data class ReportSnapshot(
    val id: String,
    val category: ReportCategory,
    val latE6: Int,
    val lonE6: Int,
    val createdAt: Long,
    val expiresAt: Long,
    val reporterSrcId: String,
    val yes: Int,
    val no: Int,
    val status: ReportStatus,
    val isServerExact: Boolean = false,
) {
    val lat: Double get() = latE6 / 1_000_000.0
    val lon: Double get() = lonE6 / 1_000_000.0

    /** Release wording: "~N/threshold" over BLE, "N/threshold" when exact from server. */
    fun countLabel(): String =
        if (isServerExact) "$yes/${category.threshold}" else "~$yes/${category.threshold}"

    fun statusBadgeText(): String = when (status) {
        ReportStatus.ESCALATED -> "Confirmed \u00B7 ${countLabel()}"
        ReportStatus.ACTIVE -> countLabel()
        ReportStatus.EXPIRED -> "Expired"
        ReportStatus.RESOLVED -> "Resolved"
    }
}

object ReportProtocol {

    /** Integer microdegrees, half away from zero (matching MEET-1 / core/reports/report.mjs). */
    fun toMicro(deg: Double): Int {
        require(deg.isFinite()) { "non-finite coordinate" }
        val m = floor(abs(deg) * 1_000_000.0 + 0.5).toInt()
        return if (deg < 0.0) -m else m
    }

    fun inBounds(latE6: Int, lonE6: Int): Boolean =
        ReportConstants.VENUE_BOUNDS.any { it.contains(latE6, lonE6) }

    fun inBounds(lat: Double, lon: Double): Boolean =
        lat.isFinite() && lon.isFinite() && inBounds(toMicro(lat), toMicro(lon))

    enum class ReportFixState {
        OK,
        NO_PERMISSION,
        WAITING_FOR_GPS,
        OUTSIDE_VENUE,
    }

    /**
     * 850023c5 FIELD-REPORT: distinguishes missing permission vs no fresh GPS fix vs outside venue.
     */
    fun classifyReportFix(
        hasLocationPermission: Boolean,
        lat: Double?,
        lon: Double?,
        fixTimeMs: Long?,
        nowMs: Long,
    ): ReportFixState {
        if (!hasLocationPermission) return ReportFixState.NO_PERMISSION
        if (lat == null || lon == null || fixTimeMs == null) return ReportFixState.WAITING_FOR_GPS
        if (nowMs - fixTimeMs > ReportConstants.FRESH_GPS_MAX_AGE_MS) return ReportFixState.WAITING_FOR_GPS
        if (!inBounds(lat, lon)) return ReportFixState.OUTSIDE_VENUE
        return ReportFixState.OK
    }

    /** Vote TTL: until report expires, capped at 3600 s, at least 1 s. */
    fun voteTtlSec(reportExpiresAt: Long, nowSec: Long): Int =
        maxOf(1L, minOf(ReportConstants.MAX_VOTE_TTL_SEC.toLong(), reportExpiresAt - nowSec)).toInt()

    fun encodeReportPayload(category: ReportCategory, latE6: Int, lonE6: Int, reporterPk32: ByteArray): ByteArray {
        require(reporterPk32.size == 32) { "reporterPk must be 32 bytes" }
        val buf = ByteBuffer.allocate(ReportConstants.REPORT_PAYLOAD_LEN).order(ByteOrder.BIG_ENDIAN)
        buf.put(ReportConstants.SELF_SIGNED_KEY_ID.toByte())
        buf.put(ReportConstants.KIND_REPORT)
        buf.put(ReportConstants.PAYLOAD_VERSION)
        buf.put(category.code.toByte())
        buf.putInt(latE6)
        buf.putInt(lonE6)
        buf.put(reporterPk32)
        return buf.array()
    }

    fun encodeVotePayload(yes: Boolean, reportId: Bytes8, voterPk32: ByteArray): ByteArray {
        require(voterPk32.size == 32) { "voterPk must be 32 bytes" }
        val buf = ByteBuffer.allocate(ReportConstants.VOTE_PAYLOAD_LEN).order(ByteOrder.BIG_ENDIAN)
        buf.put(ReportConstants.SELF_SIGNED_KEY_ID.toByte())
        buf.put(ReportConstants.KIND_VOTE)
        buf.put(ReportConstants.PAYLOAD_VERSION)
        buf.put(if (yes) 1 else 0)
        buf.put(reportId.bytes)
        buf.put(voterPk32)
        return buf.array()
    }

    fun encodeResolvePayload(keyId: Int, reportId: Bytes8): ByteArray {
        require(keyId in 1..255) { "organizer key_id must be 1..255" }
        val buf = ByteBuffer.allocate(ReportConstants.RESOLVE_PAYLOAD_LEN).order(ByteOrder.BIG_ENDIAN)
        buf.put(keyId.toByte())
        buf.put(ReportConstants.KIND_RESOLVE)
        buf.put(ReportConstants.PAYLOAD_VERSION)
        buf.put(reportId.bytes)
        return buf.array()
    }

    fun buildReportFrame(
        seed32: ByteArray,
        msgId: Bytes8,
        createdAt: Long,
        category: ReportCategory,
        lat: Double,
        lon: Double,
    ): LinkUpFrame {
        val latE6 = toMicro(lat)
        val lonE6 = toMicro(lon)
        require(inBounds(latE6, lonE6)) { "outside festival bbox" }
        val pk = Ed25519Crypto.publicKeyFromSeed(seed32)
        val srcId = Ed25519Crypto.orgSrcId(pk)
        require(srcId.isValidUserId()) { "reserved src_id" }
        val payload = encodeReportPayload(category, latE6, lonE6, pk)
        return signBcastFrame(seed32, srcId, msgId, createdAt, category.ttlSec, payload)
    }

    fun buildVoteFrame(
        seed32: ByteArray,
        msgId: Bytes8,
        createdAt: Long,
        ttlSec: Int,
        reportId: Bytes8,
        yes: Boolean,
    ): LinkUpFrame {
        require(ttlSec in 1..ReportConstants.MAX_VOTE_TTL_SEC) { "vote ttl out of range" }
        val pk = Ed25519Crypto.publicKeyFromSeed(seed32)
        val srcId = Ed25519Crypto.orgSrcId(pk)
        require(srcId.isValidUserId()) { "reserved src_id" }
        val payload = encodeVotePayload(yes, reportId, pk)
        return signBcastFrame(seed32, srcId, msgId, createdAt, ttlSec, payload)
    }

    fun buildResolveFrame(
        orgSeed32: ByteArray,
        keyId: Int,
        msgId: Bytes8,
        createdAt: Long,
        reportId: Bytes8,
    ): LinkUpFrame {
        val pk = Ed25519Crypto.publicKeyFromSeed(orgSeed32)
        val srcId = Ed25519Crypto.orgSrcId(pk)
        val payload = encodeResolvePayload(keyId, reportId)
        return signBcastFrame(orgSeed32, srcId, msgId, createdAt, ReportConstants.RESOLVE_TTL_SEC, payload)
    }

    private fun signBcastFrame(
        seed32: ByteArray,
        srcId: Bytes8,
        msgId: Bytes8,
        createdAt: Long,
        ttlSec: Int,
        payload: ByteArray,
    ): LinkUpFrame {
        val unsigned = LinkUpFrame(
            version = BleSpec.VERSION,
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = ReportConstants.MAX_HOPS,
            reserved = 0x00,
            msgId = msgId,
            createdAt = createdAt,
            ttlSec = ttlSec,
            srcId = srcId,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(seed32, FrameCodec.signedBytes(unsigned))
        return unsigned.copy(signature = sig)
    }

    /**
     * ORG-ANDROID (task `4971d189`): the BCAST payload `kind` byte of a raw frame, read with the
     * same offsets [decodeFrame] uses (`payload[1]`, after the 38-byte header and the hop trace).
     * Used only to decide *which* frames the online transport may post — the server decodes with
     * `core/reports/report.mjs`, and this app decodes with [decodeFrame]: there is no second
     * decoder anywhere.
     */
    fun frameKindByte(raw: ByteArray): Byte? {
        if (raw.size <= BleSpec.HEADER_SIZE) return null
        if (raw[0] != BleSpec.VERSION || raw[1] != BleSpec.TYPE_BCAST) return null
        val hopCount = raw[3].toInt() and 0xFF
        val kindOffset = BleSpec.HEADER_SIZE + BleSpec.ID_SIZE * hopCount + 1
        if (raw.size <= kindOffset) return null
        return raw[kindOffset]
    }

    /** True for the three kinds §6 frame sync transports (REPORT 0x03, VOTE 0x04, RESOLVE 0x05). */
    fun isReportSyncFrame(raw: ByteArray): Boolean =
        when (frameKindByte(raw)) {
            ReportConstants.KIND_REPORT, ReportConstants.KIND_VOTE, ReportConstants.KIND_RESOLVE -> true
            else -> false
        }

    /**
     * Exact decode + signature verification matching `core/reports/report.mjs#decodeFrame`
     * (including `41d63b1` `src_id_reserved` check).
     */
    fun decodeFrame(raw: ByteArray, orgKeys: Map<Int, ByteArray>): ReportDecodeResult {
        if (raw.size < BleSpec.HEADER_SIZE) return ReportDecodeResult.Error("length")
        if (raw[0] != BleSpec.VERSION || raw[1] != BleSpec.TYPE_BCAST) {
            return ReportDecodeResult.Error("not_bcast")
        }
        val buf = ByteBuffer.wrap(raw).order(ByteOrder.BIG_ENDIAN)
        val hopCount = raw[3].toInt() and 0xFF
        val payloadLen = buf.getShort(36).toInt() and 0xFFFF
        val traceEnd = BleSpec.HEADER_SIZE + BleSpec.ID_SIZE * hopCount
        if (raw.size != traceEnd + payloadLen + BleSpec.SIGNATURE_SIZE) {
            return ReportDecodeResult.Error("length")
        }
        val dstId = Bytes8(raw.copyOfRange(28, 36))
        if (!dstId.isBroadcast()) return ReportDecodeResult.Error("dst_id")
        val srcId = Bytes8(raw.copyOfRange(20, 28))
        if (!srcId.isValidUserId()) return ReportDecodeResult.Error("src_id_reserved")

        val header = raw.copyOfRange(0, BleSpec.HEADER_SIZE)
        val payload = raw.copyOfRange(traceEnd, traceEnd + payloadLen)
        val sig = raw.copyOfRange(traceEnd + payloadLen, raw.size)
        if (payload.size < 3) return ReportDecodeResult.Error("payload_len")

        val keyId = payload[0].toInt() and 0xFF
        val kind = payload[1]
        val msgIdHex = raw.copyOfRange(6, 14).toLowerHex()
        val createdAt = buf.getInt(14).toLong() and 0xFFFFFFFFL
        val ttlSec = buf.getShort(18).toInt() and 0xFFFF
        val srcIdHex = srcId.toHex()

        if (kind != ReportConstants.KIND_REPORT &&
            kind != ReportConstants.KIND_VOTE &&
            kind != ReportConstants.KIND_RESOLVE
        ) {
            return ReportDecodeResult.Error("unknown_kind")
        }
        if (payload[2] != ReportConstants.PAYLOAD_VERSION) {
            return ReportDecodeResult.Error("payload_version")
        }

        val signed = ByteArray(BleSpec.HEADER_SIZE + payload.size)
        System.arraycopy(header, 0, signed, 0, BleSpec.HEADER_SIZE)
        signed[3] = 0x00 // hop_count = 0 (SPEC §7.1)
        System.arraycopy(payload, 0, signed, BleSpec.HEADER_SIZE, payload.size)

        if (kind == ReportConstants.KIND_RESOLVE) {
            if (payloadLen != ReportConstants.RESOLVE_PAYLOAD_LEN) {
                return ReportDecodeResult.Error("payload_len")
            }
            val pk = orgKeys[keyId]
            if (keyId == ReportConstants.SELF_SIGNED_KEY_ID || pk == null) {
                return ReportDecodeResult.Error("unknown_key")
            }
            if (Ed25519Crypto.orgSrcId(pk) != srcId) return ReportDecodeResult.Error("src_id")
            if (!Ed25519Crypto.verify(pk, signed, sig)) return ReportDecodeResult.Error("signature")
            val reportIdHex = payload.copyOfRange(3, 11).toLowerHex()
            return ReportDecodeResult.Ok(
                DecodedReportEvent.Resolve(
                    msgId = msgIdHex,
                    createdAt = createdAt,
                    ttlSec = ttlSec,
                    srcId = srcIdHex,
                    hopCount = hopCount,
                    keyId = keyId,
                    reportId = reportIdHex,
                )
            )
        }

        // REPORT / VOTE: self-signed by anonymous key in payload[12..44)
        if (keyId != ReportConstants.SELF_SIGNED_KEY_ID) return ReportDecodeResult.Error("key_id")
        val expectedLen = if (kind == ReportConstants.KIND_REPORT) {
            ReportConstants.REPORT_PAYLOAD_LEN
        } else {
            ReportConstants.VOTE_PAYLOAD_LEN
        }
        if (payloadLen != expectedLen) return ReportDecodeResult.Error("payload_len")

        val pk = payload.copyOfRange(12, 44)
        if (Ed25519Crypto.orgSrcId(pk) != srcId) return ReportDecodeResult.Error("src_id")
        if (!Ed25519Crypto.verify(pk, signed, sig)) return ReportDecodeResult.Error("signature")

        if (kind == ReportConstants.KIND_REPORT) {
            val cat = ReportCategory.fromCode(payload[3].toInt() and 0xFF)
                ?: return ReportDecodeResult.Error("category")
            val pBuf = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
            val latE6 = pBuf.getInt(4)
            val lonE6 = pBuf.getInt(8)
            if (!inBounds(latE6, lonE6)) return ReportDecodeResult.Error("out_of_bounds")
            if (ttlSec != cat.ttlSec) return ReportDecodeResult.Error("ttl")
            return ReportDecodeResult.Ok(
                DecodedReportEvent.Report(
                    msgId = msgIdHex,
                    createdAt = createdAt,
                    ttlSec = ttlSec,
                    srcId = srcIdHex,
                    hopCount = hopCount,
                    category = cat,
                    latE6 = latE6,
                    lonE6 = lonE6,
                )
            )
        }

        val voteByte = payload[3].toInt() and 0xFF
        if (voteByte > 1) return ReportDecodeResult.Error("vote_value")
        if (ttlSec < 1 || ttlSec > ReportConstants.MAX_VOTE_TTL_SEC) {
            return ReportDecodeResult.Error("ttl")
        }
        val reportIdHex = payload.copyOfRange(4, 12).toLowerHex()
        return ReportDecodeResult.Ok(
            DecodedReportEvent.Vote(
                msgId = msgIdHex,
                createdAt = createdAt,
                ttlSec = ttlSec,
                srcId = srcIdHex,
                hopCount = hopCount,
                yes = voteByte == 1,
                reportId = reportIdHex,
            )
        )
    }

    /** Decode a LinkUpFrame already verified by RelayEngine into a DecodedReportEvent. */
    fun extractVerifiedEvent(frame: LinkUpFrame): DecodedReportEvent? {
        if (frame.type != FrameType.BCAST || frame.payload.size < 3) return null
        val kind = frame.payload[1]
        val msgIdHex = frame.msgId.toHex()
        val srcIdHex = frame.srcId.toHex()
        return when (kind) {
            ReportConstants.KIND_REPORT -> {
                if (frame.payload.size != ReportConstants.REPORT_PAYLOAD_LEN) return null
                val cat = ReportCategory.fromCode(frame.payload[3].toInt() and 0xFF) ?: return null
                val pBuf = ByteBuffer.wrap(frame.payload).order(ByteOrder.BIG_ENDIAN)
                DecodedReportEvent.Report(
                    msgId = msgIdHex,
                    createdAt = frame.createdAt,
                    ttlSec = frame.ttlSec,
                    srcId = srcIdHex,
                    hopCount = frame.hopCount,
                    category = cat,
                    latE6 = pBuf.getInt(4),
                    lonE6 = pBuf.getInt(8),
                )
            }
            ReportConstants.KIND_VOTE -> {
                if (frame.payload.size != ReportConstants.VOTE_PAYLOAD_LEN) return null
                val voteByte = frame.payload[3].toInt() and 0xFF
                if (voteByte > 1) return null
                DecodedReportEvent.Vote(
                    msgId = msgIdHex,
                    createdAt = frame.createdAt,
                    ttlSec = frame.ttlSec,
                    srcId = srcIdHex,
                    hopCount = frame.hopCount,
                    yes = voteByte == 1,
                    reportId = frame.payload.copyOfRange(4, 12).toLowerHex(),
                )
            }
            ReportConstants.KIND_RESOLVE -> {
                if (frame.payload.size != ReportConstants.RESOLVE_PAYLOAD_LEN) return null
                DecodedReportEvent.Resolve(
                    msgId = msgIdHex,
                    createdAt = frame.createdAt,
                    ttlSec = frame.ttlSec,
                    srcId = srcIdHex,
                    hopCount = frame.hopCount,
                    keyId = frame.payload[0].toInt() and 0xFF,
                    reportId = frame.payload.copyOfRange(3, 11).toLowerHex(),
                )
            }
            else -> null
        }
    }

    /** Symmetric sender-side rate limit: |now - t| < 600 s, max 3 reports (41d63b1). */
    fun canSendReport(ownReportTimes: List<Long>, nowSec: Long): Boolean {
        val recent = ownReportTimes.count { abs(nowSec - it) < ReportConstants.RATE_LIMIT_WINDOW_SEC }
        return recent < ReportConstants.RATE_LIMIT_REPORTS
    }

    /** AUDIT-7: haversine distance in metres via the single helper [org.linkup.app.signal.GeoMath]. */
    fun distanceM(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double =
        GeoMath.distanceMeters(lat1, lon1, lat2, lon2, ReportConstants.EARTH_RADIUS_M)

    /** "Is this still valid?" once per report, <= 50 m, never for own reports or after voting. */
    fun shouldPrompt(
        status: ReportStatus,
        distanceM: Double,
        isOwnReport: Boolean,
        alreadyVoted: Boolean,
        alreadyPrompted: Boolean,
    ): Boolean =
        (status == ReportStatus.ACTIVE || status == ReportStatus.ESCALATED) &&
            distanceM <= ReportConstants.PROMPT_RADIUS_M &&
            !isOwnReport &&
            !alreadyVoted &&
            !alreadyPrompted
}

/**
 * Deterministic report state machine matching `core/reports/report.mjs#ReportStore` (+ 41d63b1).
 */
class ReportStore {
    private data class Record(
        val id: String,
        val category: ReportCategory,
        val latE6: Int,
        val lonE6: Int,
        val createdAt: Long,
        val expiresAt: Long,
        val reporter: String,
        val votes: LinkedHashMap<String, Boolean> = LinkedHashMap(),
        var resolved: Boolean = false,
        /** ORG-ANDROID (LOW-6 §6): the authoritative counts/status from the server, once seen. */
        var server: ServerView? = null,
    )

    /**
     * The server's exact view of one report: **counts only**.
     *
     * The HTTPS `status` string is deliberately *not* part of this view. A resolution may only be
     * rendered from a signed `RESOLVE` frame that verified (LOW-6 §2.3/§4.4), so an unsigned JSON
     * status is at most a hint that makes us re-fetch (see [drainResolutionClaims]); it can never
     * hide a pin. This is the same trust boundary the iOS client had to fix.
     */
    private data class ServerView(val yes: Int, val no: Int)

    private val reports = LinkedHashMap<String, Record>()
    private val acceptedByReporter = HashMap<String, MutableList<Long>>()
    private val pendingVotes = ArrayDeque<DecodedReportEvent.Vote>()
    private val resolvedIds = HashSet<String>()

    /** Reports whose counts came from the server: the only ones shown without "~". */
    private val exactIds = HashSet<String>()

    /**
     * Reports the server *claimed* resolved without a verified RESOLVE frame. Never rendered, never
     * persisted: the caller drains this and re-reads the feed (cursor reset) so the signed on-chain
     * `RESOLVE` frame can arrive through `frames[]`. Bounded, and each id is claimed once so an
     * unbacked claim cannot become an endless re-fetch loop.
     */
    private val resolutionClaims = LinkedHashSet<String>()

    /** Ids already claimed once (so a persistent unbacked claim stops asking). */
    private val claimedResolutionIds = HashSet<String>()

    @Synchronized
    fun apply(event: DecodedReportEvent): String = when (event) {
        is DecodedReportEvent.Report -> applyReport(event)
        is DecodedReportEvent.Vote -> applyVote(event)
        is DecodedReportEvent.Resolve -> applyResolve(event)
    }

    private fun applyReport(e: DecodedReportEvent.Report): String {
        if (reports.containsKey(e.msgId)) return "duplicate"
        val prev = acceptedByReporter[e.srcId].orEmpty()
        val recentCount = prev.count { abs(e.createdAt - it) < ReportConstants.RATE_LIMIT_WINDOW_SEC }
        if (recentCount >= ReportConstants.RATE_LIMIT_REPORTS) return "rate_limited"
        acceptedByReporter.getOrPut(e.srcId) { ArrayList() }.add(e.createdAt)
        reports[e.msgId] = Record(
            id = e.msgId,
            category = e.category,
            latE6 = e.latE6,
            lonE6 = e.lonE6,
            createdAt = e.createdAt,
            expiresAt = e.createdAt + e.category.ttlSec.toLong(),
            reporter = e.srcId,
            resolved = resolvedIds.contains(e.msgId),
        )
        val waiting = ArrayList<DecodedReportEvent.Vote>()
        val it = pendingVotes.iterator()
        while (it.hasNext()) {
            val v = it.next()
            if (v.reportId == e.msgId) {
                waiting.add(v)
                it.remove()
            }
        }
        for (v in waiting) applyVote(v)
        return "accepted"
    }

    private fun applyVote(e: DecodedReportEvent.Vote): String {
        val r = reports[e.reportId]
        if (r == null) {
            if (pendingVotes.size >= ReportConstants.MAX_PENDING_VOTES) {
                pendingVotes.removeFirst()
            }
            pendingVotes.addLast(e)
            return "pending"
        }
        if (e.srcId == r.reporter) return "own_report"
        if (r.votes.containsKey(e.srcId)) return "duplicate_voter"
        r.votes[e.srcId] = e.yes
        return "counted"
    }

    private fun applyResolve(e: DecodedReportEvent.Resolve): String {
        resolvedIds.add(e.reportId)
        val r = reports[e.reportId]
        if (r != null) r.resolved = true
        return if (r != null) "resolved" else "resolved_unknown"
    }

    @Synchronized
    fun state(id: String, nowSec: Long): ReportStateSummary? {
        val r = reports[id] ?: return null
        return computeState(r, nowSec)
    }

    @Synchronized
    fun hasVoted(reportId: String, voterSrcId: String): Boolean =
        reports[reportId]?.votes?.containsKey(voterSrcId) == true

    /**
     * ORG-ANDROID (`4971d189`, LOW-6 §6 / §5.2): merges the server's authoritative view.
     *
     * This is the **only** path that sets `isServerExact`, which is what lets the UI drop the "~"
     * prefix: counts learned over BLE are a subset (this phone hears some votes), the server's are
     * the full set. A row the server knows and this phone does not is created here (no reporter
     * identity — the server never exposes one), so an online phone also sees reports it never
     * received over BLE. Returns how many rows were applied.
     *
     * **Trust boundary (review F2).** Only the exact `yes`/`no` counts are taken from this unsigned
     * feed. The JSON `status` is *not* trusted for rendering: a report is `resolved` only after a
     * signed `RESOLVE` frame verified and was applied through [apply], and `expired` only from the
     * LOW-6 §4.4 rules over signed data (TTL / `no > yes + 1`). A server that claims `resolved` gets
     * [drainResolutionClaims] instead, which makes the caller re-read the feed so the signed frame
     * arrives via `frames[]` — an unsigned string can never hide a pin, and nothing is latched or
     * persisted from it.
     */
    @Synchronized
    fun applyServerReports(items: List<ServerReportItem>): Int {
        var applied = 0
        for (item in items) {
            val category = ReportCategory.fromCode(item.category) ?: continue
            if (item.reportId.length != 16) continue
            if (item.createdAt <= 0L) continue
            val latE6 = e6FromDecimal(item.lat) ?: continue
            val lonE6 = e6FromDecimal(item.lon) ?: continue
            val view = ServerView(item.yes.coerceAtLeast(0), item.no.coerceAtLeast(0))
            val existing = reports[item.reportId]
            if (existing == null) {
                reports[item.reportId] = Record(
                    id = item.reportId,
                    category = category,
                    latE6 = latE6,
                    lonE6 = lonE6,
                    createdAt = item.createdAt,
                    expiresAt = if (item.expiresAt > 0L) item.expiresAt else item.createdAt + category.ttlSec,
                    reporter = "",
                    // Never from the JSON: only a verified RESOLVE frame may set this.
                    resolved = false,
                    server = view,
                )
            } else {
                existing.server = view
            }
            if (ReportStatus.fromWire(item.status) == ReportStatus.RESOLVED &&
                claimedResolutionIds.add(item.reportId)
            ) {
                resolutionClaims.add(item.reportId)
            }
            exactIds.add(item.reportId)
            applied++
        }
        return applied
    }

    /**
     * Ids the server claimed `resolved` without a verified RESOLVE frame, drained so the caller can
     * reset its `?since=` cursor and re-read. Each id is reported at most once.
     */
    @Synchronized
    fun drainResolutionClaims(): List<String> {
        if (resolutionClaims.isEmpty()) return emptyList()
        val out = resolutionClaims.toList()
        resolutionClaims.clear()
        return out
    }

    /** True once this report's counts/status came from the server (LOW-6 §6): exact, no "~". */
    @Synchronized
    fun isServerExact(reportId: String): Boolean = exactIds.contains(reportId)

    /** Drops the exact-view markers and any pending claim (used when the opt-in is turned off). */
    @Synchronized
    fun forgetServerViews() {
        exactIds.clear()
        resolutionClaims.clear()
        claimedResolutionIds.clear()
        for (r in reports.values) r.server = null
    }

    /** 6-decimal string -> microdegrees, half away from zero, exactly like [ReportProtocol.toMicro]. */
    private fun e6FromDecimal(value: String): Int? {
        if (value.isBlank()) return null
        val d = value.toDoubleOrNull() ?: return null
        if (!d.isFinite() || d < -180.0 || d > 180.0) return null
        return ReportProtocol.toMicro(d)
    }

    @Synchronized
    fun snapshot(reportId: String, nowSec: Long): ReportSnapshot? {
        val r = reports[reportId] ?: return null
        val st = computeState(r, nowSec)
        return ReportSnapshot(
            id = r.id,
            category = r.category,
            latE6 = r.latE6,
            lonE6 = r.lonE6,
            createdAt = r.createdAt,
            expiresAt = r.expiresAt,
            reporterSrcId = r.reporter,
            yes = st.yes,
            no = st.no,
            status = st.status,
            isServerExact = exactIds.contains(r.id),
        )
    }

    /** Active & escalated reports visible on the map (resolved & expired excluded). */
    @Synchronized
    fun visibleReports(nowSec: Long): List<ReportSnapshot> {
        val out = ArrayList<ReportSnapshot>()
        for (r in reports.values) {
            val st = computeState(r, nowSec)
            if (st.status == ReportStatus.ACTIVE || st.status == ReportStatus.ESCALATED) {
                out.add(
                    ReportSnapshot(
                        id = r.id,
                        category = r.category,
                        latE6 = r.latE6,
                        lonE6 = r.lonE6,
                        createdAt = r.createdAt,
                        expiresAt = r.expiresAt,
                        reporterSrcId = r.reporter,
                        yes = st.yes,
                        no = st.no,
                        status = st.status,
                        isServerExact = exactIds.contains(r.id),
                    )
                )
            }
        }
        out.sortWith(
            compareByDescending<ReportSnapshot> { it.status == ReportStatus.ESCALATED }
                .thenByDescending { it.createdAt }
        )
        return out
    }

    private fun computeState(r: Record, nowSec: Long): ReportStateSummary {
        // LOW-6 §6: counts learned from the server are exact and already carry the §4.4 status.
        r.server?.let { server ->
            // Exact counts from the server, but the STATUS is always this phone's own §4.4 decision
            // over signed data: `r.resolved` is set only by a verified RESOLVE frame, and expiry
            // comes from the frame's own created_at + category TTL. No JSON status is consulted.
            return ReportStateSummary(
                yes = server.yes,
                no = server.no,
                status = localStatus(r, nowSec, yes = server.yes, no = server.no),
            )
        }
        var yes = 0
        var no = 0
        for (v in r.votes.values) {
            if (v) yes++ else no++
        }
        return ReportStateSummary(yes = yes, no = no, status = localStatus(r, nowSec, yes, no))
    }

    /** LOW-6 §4.4 status rules applied to this phone's own BLE view (first match wins). */
    private fun localStatus(
        r: Record,
        nowSec: Long,
        yes: Int = r.votes.values.count { it },
        no: Int = r.votes.values.count { !it },
    ): ReportStatus = when {
        r.resolved -> ReportStatus.RESOLVED
        nowSec >= r.expiresAt || no > yes + 1 -> ReportStatus.EXPIRED
        yes >= r.category.threshold -> ReportStatus.ESCALATED
        else -> ReportStatus.ACTIVE
    }
}

// MARK: - Server sync interface + in-memory mock (LOW-6 §6 — ships OFF, zero URLs/secrets)

data class PostFrameResponse(
    val accepted: Boolean,
    val msgId: String? = null,
    val reason: String? = null,
)

data class ServerReportItem(
    val reportId: String,
    val category: Int,
    val lat: String,
    val lon: String,
    val createdAt: Long,
    val expiresAt: Long,
    val yes: Int,
    val no: Int,
    val status: String,
)

data class ActiveReportsResponse(
    val serverTime: Long,
    val reports: List<ServerReportItem>,
    val frames: List<ByteArray>,
)

interface ReportSyncService {
    fun postFrame(frame: ByteArray): PostFrameResponse
    fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse
}
