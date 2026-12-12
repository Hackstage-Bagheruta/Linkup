package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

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
    RESOLVED("resolved"),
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

    // Inclusive festival bounds (MEET-1 §1 / LOW-6 §2.2)
    const val MIN_LAT: Double = 43.945
    const val MAX_LAT: Double = 43.985
    const val MIN_LON: Double = 28.610
    const val MAX_LON: Double = 28.665
    const val MIN_LAT_E6: Int = 43_945_000
    const val MAX_LAT_E6: Int = 43_985_000
    const val MIN_LON_E6: Int = 28_610_000
    const val MAX_LON_E6: Int = 28_665_000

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
        latE6 in ReportConstants.MIN_LAT_E6..ReportConstants.MAX_LAT_E6 &&
            lonE6 in ReportConstants.MIN_LON_E6..ReportConstants.MAX_LON_E6

    fun inBounds(lat: Double, lon: Double): Boolean =
        lat.isFinite() && lon.isFinite() && inBounds(toMicro(lat), toMicro(lon))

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

    /** Haversine distance in metres (mean Earth radius 6,371,008.8 m). */
    fun distanceM(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val rad = Math.PI / 180.0
        val dLat = (lat2 - lat1) * rad
        val dLon = (lon2 - lon1) * rad
        val sLat = sin(dLat / 2.0)
        val sLon = sin(dLon / 2.0)
        val a = sLat * sLat + cos(lat1 * rad) * cos(lat2 * rad) * sLon * sLon
        return 2.0 * ReportConstants.EARTH_RADIUS_M * asin(min(1.0, sqrt(a)))
    }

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
    )

    private val reports = LinkedHashMap<String, Record>()
    private val acceptedByReporter = HashMap<String, MutableList<Long>>()
    private val pendingVotes = ArrayDeque<DecodedReportEvent.Vote>()
    private val resolvedIds = HashSet<String>()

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
        var yes = 0
        var no = 0
        for (v in r.votes.values) {
            if (v) yes++ else no++
        }
        val status = when {
            r.resolved -> ReportStatus.RESOLVED
            nowSec >= r.expiresAt || no > yes + 1 -> ReportStatus.EXPIRED
            yes >= r.category.threshold -> ReportStatus.ESCALATED
            else -> ReportStatus.ACTIVE
        }
        return ReportStateSummary(yes = yes, no = no, status = status)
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

/**
 * Pure local mock implementing §6 JSON/frame contract for unit tests (zero network, zero secrets).
 */
class MockReportSyncService(
    private val orgKeys: Map<Int, ByteArray>,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
) : ReportSyncService {
    private val store = ReportStore()
    private val storedFrames = LinkedHashMap<String, ByteArray>()

    @Synchronized
    override fun postFrame(frame: ByteArray): PostFrameResponse {
        return when (val decoded = ReportProtocol.decodeFrame(frame, orgKeys)) {
            is ReportDecodeResult.Error -> PostFrameResponse(accepted = false, reason = decoded.reason)
            is ReportDecodeResult.Ok -> {
                val ev = decoded.event
                storedFrames.putIfAbsent(ev.msgId, frame.copyOf())
                store.apply(ev)
                PostFrameResponse(accepted = true, msgId = ev.msgId)
            }
        }
    }

    @Synchronized
    override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
        val now = clockSec()
        val items = store.visibleReports(now)
            .filter { it.createdAt >= sinceUnixSec }
            .map { r ->
                ServerReportItem(
                    reportId = r.id,
                    category = r.category.code,
                    lat = String.format(Locale.US, "%.6f", r.lat),
                    lon = String.format(Locale.US, "%.6f", r.lon),
                    createdAt = r.createdAt,
                    expiresAt = r.expiresAt,
                    yes = r.yes,
                    no = r.no,
                    status = r.status.wireName,
                )
            }
        return ActiveReportsResponse(
            serverTime = now,
            reports = items,
            frames = storedFrames.values.map { it.copyOf() },
        )
    }

    fun encodeGetActiveJson(sinceUnixSec: Long): String {
        val resp = fetchActive(sinceUnixSec)
        val root = JSONObject()
        root.put("server_time", resp.serverTime)
        val repArr = JSONArray()
        for (r in resp.reports) {
            repArr.put(
                JSONObject()
                    .put("report_id", r.reportId)
                    .put("category", r.category)
                    .put("lat", r.lat)
                    .put("lon", r.lon)
                    .put("created_at", r.createdAt)
                    .put("expires_at", r.expiresAt)
                    .put("yes", r.yes)
                    .put("no", r.no)
                    .put("status", r.status)
            )
        }
        root.put("reports", repArr)
        val frameArr = JSONArray()
        for (f in resp.frames) frameArr.put(f.toLowerHex())
        root.put("frames", frameArr)
        return root.toString()
    }
}
