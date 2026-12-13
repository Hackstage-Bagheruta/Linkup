package org.linkup.app.protocol

import org.linkup.app.ui.MeetFormatResult
import org.linkup.app.ui.MeetLinkCodec
import org.linkup.app.ui.MeetLinkConstants
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor

/**
 * PIN-1 (docs/spec/PIN-1.md): a friend's location as a STATIC PIN shared with explicit consent.
 * Exact Kotlin port of `core/meet/pin_link.mjs`; the last line of an ordinary end-to-end encrypted
 * MSG carries the pin/request/decline, so there is no wire change and old clients show text.
 *
 * Reused, never re-derived: MEET-1's 6-dp rounding and 280-byte composer; the venue
 * `selection_bbox` admission/attribution from `fixtures/map/venues.json`; the radar distance and
 * bearing helpers (R = 6 371 000 m). Every vector in `core/meet/traces/pin_vectors.json` is
 * replayed by [PinLinkTest].
 */
/** English copy shared with the iOS PIN-1 card/composer (docs/spec/PIN-1.md §2.4, §4). */
object PinStrings {
    const val SEND_LOCATION = "Send location"
    const val REQUEST_LOCATION = "Request location"
    const val REQUEST_SENTENCE = "Where are you?"
    const val PIN_SENTENCE = "Here I am"
    const val DECLINE_SENTENCE = "Not sharing my location right now."
    const val ACCEPT = "Accept"
    const val DECLINE = "Decline"
    const val DECLINED = "Declined"
    const val FIND = "Find"
    const val WAITING_FOR_FIX = "Waiting for your location"
    const val EXPIRED = "Pin expired"

    fun venueName(id: String?): String = when (id) {
        "nibiru" -> "Nibiru"
        "halo" -> "Hala Halo"
        "beach_please" -> "Beach Please"
        null -> "the festival"
        else -> id.replace('_', ' ').replaceFirstChar { it.titlecase() }
    }
}

object PinConstants {
    const val PIN_SCHEME: String = "linkup://pin?"
    const val REQUEST_LINE: String = "linkup://pinreq"
    const val DECLINE_LINE: String = "linkup://pinreq?decline"
    const val MAX_MESSAGE_BYTES: Int = MeetLinkConstants.MAX_MESSAGE_BYTES
    const val MIN_ACC_M: Int = 1
    const val MAX_ACC_M: Int = 999
    const val MAX_T: Long = 9_999_999_999L
    const val TTL_SEC: Long = 1800
    const val FUTURE_SKEW_SEC: Long = 300
    /** PIN-1 v1.1 (human-lead directive, matches iOS DirectPinNav): inside this radius "You're right here". */
    const val ARRIVED_M: Double = 3.0
    /** Inside this radius the friend's own BLE proximity may be shown next to the arrow. */
    const val BLE_HANDOFF_M: Double = 15.0
    const val LABEL_EXPIRED: String = "Pin expired"
    const val LABEL_FUTURE: String = "Pin not valid yet"
    const val LABEL_NO_FIX: String = "Waiting for your location"
}

enum class PinStatus(val wire: String) {
    FRESH("fresh"),
    EXPIRED("expired"),
    FUTURE("future"),
}

enum class GuidanceState(val wire: String) {
    ARROW("arrow"),
    ARRIVED("arrived"),
    EXPIRED("expired"),
    NO_FIX("no_fix"),
}

class PinLinkException(val code: String) : IllegalArgumentException(code)

data class PinFix(val lat: Double, val lon: Double, val accM: Double, val t: Double)

data class ParsedPin(
    val sentence: String,
    val lat: String,
    val lon: String,
    val acc: Int,
    val t: Long,
    val venueId: String?,
) {
    val latValue: Double get() = lat.toDouble()
    val lonValue: Double get() = lon.toDouble()
}

sealed class ParsedPinMessage {
    data class Pin(val value: ParsedPin) : ParsedPinMessage()
    data class Request(val sentence: String) : ParsedPinMessage()
    data class Decline(val sentence: String) : ParsedPinMessage()
}

data class PinGuidance(
    val state: GuidanceState,
    val bearingDeg: Double?,
    val distanceM: Int?,
    /** PIN-1 v1.1: true inside [PinConstants.BLE_HANDOFF_M] on the arrow/arrived rows. */
    val bleCloseRange: Boolean = false,
    val label: String,
)

object PinLinkCodec {
    private val PIN_RE = Regex(
        "^linkup://pin\\?lat=(-?\\d{1,3}\\.\\d{6})&lon=(-?\\d{1,3}\\.\\d{6})&acc=([1-9]\\d{0,2})&t=([1-9]\\d{0,9})$",
    )

    /** Sender: whole metres rounded UP, so the arrived radius never understates the uncertainty. */
    fun accToWire(accM: Double): Int {
        if (!accM.isFinite() || accM <= 0.0) throw PinLinkException("invalid_accuracy")
        val acc = maxOf(PinConstants.MIN_ACC_M, ceil(accM).toInt())
        if (acc > PinConstants.MAX_ACC_M) throw PinLinkException("accuracy_too_poor")
        return acc
    }

    /** Sender: the fix's own timestamp, floored to whole unix seconds. */
    fun tToWire(tSec: Double): Long {
        if (!tSec.isFinite()) throw PinLinkException("invalid_time")
        val t = floor(tSec).toLong()
        if (t < 1L || t > PinConstants.MAX_T) throw PinLinkException("invalid_time")
        return t
    }

    fun pinStatus(t: Long, now: Double): PinStatus {
        if (now - t > PinConstants.TTL_SEC) return PinStatus.EXPIRED
        if (t - now > PinConstants.FUTURE_SKEW_SEC) return PinStatus.FUTURE
        return PinStatus.FRESH
    }

    /**
     * The pin line for the sender's OWN fix. Refusal codes are the vector strings:
     * invalid_coordinate, out_of_bounds, invalid_accuracy, accuracy_too_poor, invalid_time,
     * stale_fix, future_fix.
     */
    fun formatPinLine(fix: PinFix?, now: Double): String {
        if (fix == null || !fix.lat.isFinite() || !fix.lon.isFinite()) {
            throw PinLinkException("invalid_coordinate")
        }
        val latE6 = MeetLinkCodec.toMicro(fix.lat)
        val lonE6 = MeetLinkCodec.toMicro(fix.lon)
        if (!ReportProtocol.inBounds(latE6.toInt(), lonE6.toInt())) {
            throw PinLinkException("out_of_bounds")
        }
        val acc = accToWire(fix.accM)
        val t = tToWire(fix.t)
        if (!now.isFinite()) throw PinLinkException("invalid_time")
        when (pinStatus(t, now)) {
            PinStatus.EXPIRED -> throw PinLinkException("stale_fix")
            PinStatus.FUTURE -> throw PinLinkException("future_fix")
            PinStatus.FRESH -> Unit
        }
        return "${PinConstants.PIN_SCHEME}lat=${MeetLinkCodec.formatMicro(latE6)}" +
            "&lon=${MeetLinkCodec.formatMicro(lonE6)}&acc=$acc&t=$t"
    }

    fun formatPinMessage(sentence: String, fix: PinFix?, now: Double): MeetFormatResult =
        MeetLinkCodec.composeMessage(sentence, formatPinLine(fix, now))

    fun formatRequestMessage(sentence: String): MeetFormatResult =
        MeetLinkCodec.composeMessage(sentence, PinConstants.REQUEST_LINE)

    fun formatDeclineMessage(sentence: String): MeetFormatResult =
        MeetLinkCodec.composeMessage(sentence, PinConstants.DECLINE_LINE)

    /** Parses a received MSG; time-independent (freshness is [pinStatus] at display time). */
    fun parsePinMessage(text: String): ParsedPinMessage? {
        val cut = text.lastIndexOf('\n')
        val last = if (cut < 0) text else text.substring(cut + 1)
        val sentence = if (cut < 0) "" else text.substring(0, cut).trimEnd()
        if (last == PinConstants.REQUEST_LINE) return ParsedPinMessage.Request(sentence)
        if (last == PinConstants.DECLINE_LINE) return ParsedPinMessage.Decline(sentence)
        val match = PIN_RE.matchEntire(last) ?: return null
        val latS = match.groupValues[1]
        val lonS = match.groupValues[2]
        val accS = match.groupValues[3]
        val tS = match.groupValues[4]
        val lat = latS.toDoubleOrNull() ?: return null
        val lon = lonS.toDoubleOrNull() ?: return null
        val latE6 = MeetLinkCodec.toMicro(lat)
        val lonE6 = MeetLinkCodec.toMicro(lon)
        // Canonical form only: a leading zero / -0.000000 is not what a sender writes.
        if (MeetLinkCodec.formatMicro(latE6) != latS || MeetLinkCodec.formatMicro(lonE6) != lonS) return null
        if (!ReportProtocol.inBounds(latE6.toInt(), lonE6.toInt())) return null
        return ParsedPinMessage.Pin(
            ParsedPin(
                sentence = sentence,
                lat = latS,
                lon = lonS,
                acc = accS.toInt(),
                t = tS.toLong(),
                venueId = ReportProtocol.resolveVenueId(latE6.toInt(), lonE6.toInt()),
            ),
        )
    }

    /** Display rounding for raw metres: <100 to 1 m, <1000 to 10 m, else to 100 m (half away). */
    fun roundDistanceM(d: Double): Int = when {
        d < 100.0 -> Radar3.roundHalfAway(d).toInt()
        d < 1000.0 -> (Radar3.roundHalfAway(d / 10.0) * 10.0).toInt()
        else -> (Radar3.roundHalfAway(d / 100.0) * 100.0).toInt()
    }

    fun formatDistance(roundedM: Int): String {
        if (roundedM < 1000) return "$roundedM m"
        val tenths = Radar3.roundHalfAway(roundedM / 100.0).toInt()
        return "${tenths / 10}.${tenths % 10} km"
    }

    /** True-north bearing rounded to 0.1 deg (half away), 360.0 folded to 0.0. */
    fun roundBearingDeg(b: Double): Double {
        val r = Radar3.roundHalfAway(b * 10.0) / 10.0
        return if (r >= 360.0) 0.0 else r
    }

    /** PIN-1 v1.1: the arrived rule on the raw distance, against the fixed 3 m radius (inclusive). */
    fun isArrived(d: Double): Boolean = d <= PinConstants.ARRIVED_M

    /** PIN-1 v1.1: the bleCloseRange rule on the raw distance, against the fixed 15 m radius (inclusive). */
    fun isBleClose(d: Double): Boolean = d <= PinConstants.BLE_HANDOFF_M

    /**
     * Compass guidance from the receiver's LIVE position toward a STATIC pin, evaluated in the
     * PIN-1 §5 order. A non-finite `now` fails closed to expired (never an arrow).
     */
    fun pinGuidance(
        ownLat: Double?,
        ownLon: Double?,
        ownAccM: Double?,
        pin: ParsedPin?,
        now: Double,
    ): PinGuidance {
        val status = if (pin == null) PinStatus.EXPIRED else pinStatus(pin.t, now)
        if (pin == null || status != PinStatus.FRESH || !now.isFinite()) {
            return PinGuidance(
                state = GuidanceState.EXPIRED,
                bearingDeg = null,
                distanceM = null,
                bleCloseRange = false,
                label = if (status == PinStatus.FUTURE) PinConstants.LABEL_FUTURE else PinConstants.LABEL_EXPIRED,
            )
        }
        val ownOk = ownLat != null && ownLon != null && ownAccM != null &&
            ownLat.isFinite() && ownLon.isFinite() && ownAccM.isFinite() && ownAccM > 0.0
        if (!ownOk) {
            return PinGuidance(
                state = GuidanceState.NO_FIX,
                bearingDeg = null,
                distanceM = null,
                bleCloseRange = false,
                label = PinConstants.LABEL_NO_FIX,
            )
        }
        val pinLat = pin.lat.toDouble()
        val pinLon = pin.lon.toDouble()
        val d = Radar3.haversineMeters(ownLat!!, ownLon!!, pinLat, pinLon)
        val distanceM = roundDistanceM(d)
        // v1.1: BLE proximity is shown inside 15 m; the fixed 3 m radius is the only arrived rule.
        val bleCloseRange = isBleClose(d)
        if (isArrived(d)) {
            return PinGuidance(
                state = GuidanceState.ARRIVED,
                bearingDeg = null,
                distanceM = distanceM,
                bleCloseRange = bleCloseRange,
                label = "You're right here (~${formatDistance(distanceM)})",
            )
        }
        return PinGuidance(
            state = GuidanceState.ARROW,
            bearingDeg = roundBearingDeg(Radar3.initialBearingDegrees(ownLat, ownLon, pinLat, pinLon)),
            distanceM = distanceM,
            bleCloseRange = bleCloseRange,
            label = "~${formatDistance(distanceM)} away",
        )
    }
}
