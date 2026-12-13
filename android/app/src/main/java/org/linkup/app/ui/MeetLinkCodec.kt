package org.linkup.app.ui

import java.text.BreakIterator
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor

/**
 * MEET-1 (3fa322a9 / docs/spec/MEET-1.md): "Meet here" link line carried inside an ordinary MSG text.
 * Exact Kotlin port of `core/meet/meet_link.mjs` — zero wire-format change.
 *
 * Format:
 *   <sentence>\nlinkup://meet?poi=<featureId>&lat=<6dp>&lon=<6dp>
 */
object MeetLinkConstants {
    const val SCHEME: String = "linkup://meet?"
    const val MAX_MESSAGE_BYTES: Int = 280
    const val ELLIPSIS: String = "\u2026" // U+2026, 3 UTF-8 bytes
    const val MAX_POI_ID_BYTES: Int = 64

    // Festival bounding box (fixtures/map/nibiru.geojson extent, padded). Inclusive.
    const val MIN_LAT: Double = 43.945
    const val MAX_LAT: Double = 43.985
    const val MIN_LON: Double = 28.610
    const val MAX_LON: Double = 28.665
}

data class MeetFormatResult(
    val message: String,
    val truncated: Boolean,
    val bytes: Int,
)

data class ParsedMeetLink(
    val sentence: String,
    val poiId: String,
    val lat: String,
    val lon: String,
) {
    val latValue: Double get() = lat.toDouble()
    val lonValue: Double get() = lon.toDouble()
}

class MeetLinkException(
    val code: String,
    message: String,
) : IllegalArgumentException(message)

object MeetLinkCodec {
    private val POI_RE = Regex("^[a-z0-9-]{1,64}$")
    private val COORD_RE = Regex("^-?\\d{1,3}\\.\\d{6}$")
    private val LINE_RE = Regex(
        "^linkup://meet\\?poi=([a-z0-9-]{1,64})&lat=(-?\\d{1,3}\\.\\d{6})&lon=(-?\\d{1,3}\\.\\d{6})$",
    )

    fun utf8Length(s: String): Int = s.toByteArray(Charsets.UTF_8).size

    /** Integer microdegrees, rounding half away from zero (IEEE-754 parity with JS `toMicro`). */
    fun toMicro(deg: Double): Long {
        if (!deg.isFinite()) throw MeetLinkException("out_of_bounds", "non-finite coordinate")
        val scaled = abs(deg) * 1_000_000.0
        val micro = floor(scaled + 0.5).toLong()
        return if (deg < 0.0) -micro else micro
    }

    /** Fixed 6 decimals from microdegrees: 43964269 -> "43.964269", -500 -> "-0.000500". */
    fun formatMicro(micro: Long): String {
        val neg = micro < 0L
        val absVal = abs(micro)
        val intPart = absVal / 1_000_000L
        val fracPart = (absVal % 1_000_000L).toString().padStart(6, '0')
        return "${if (neg) "-" else ""}$intPart.$fracPart"
    }

    fun inBounds(lat: Double, lon: Double): Boolean =
        lat in MeetLinkConstants.MIN_LAT..MeetLinkConstants.MAX_LAT &&
            lon in MeetLinkConstants.MIN_LON..MeetLinkConstants.MAX_LON

    fun canFormat(poiId: String, lat: Double, lon: Double): Boolean = try {
        formatLink(poiId, lat, lon)
        true
    } catch (_: MeetLinkException) {
        false
    }

    /** Formats the link line alone. Throws [MeetLinkException] on invalid POI id or out-of-bounds coords. */
    fun formatLink(poiId: String, lat: Double, lon: Double): String {
        if (!POI_RE.matches(poiId)) {
            throw MeetLinkException("invalid_poi", "invalid poi id: $poiId")
        }
        val latS = formatMicro(toMicro(lat))
        val lonS = formatMicro(toMicro(lon))
        if (!inBounds(latS.toDouble(), lonS.toDouble())) {
            throw MeetLinkException("out_of_bounds", "outside festival bbox")
        }
        return "${MeetLinkConstants.SCHEME}poi=$poiId&lat=$latS&lon=$lonS"
    }

    /**
     * Full MSG text: trimmed sentence + "\n" + link.
     * Cuts the sentence on extended grapheme cluster boundaries so total UTF-8 bytes <= 280.
     * Never cuts the link. Empty trimmed sentence produces the link alone (no leading newline).
     */
    fun formatMessage(sentence: String, poiId: String, lat: Double, lon: Double): MeetFormatResult =
        composeMessage(sentence, formatLink(poiId, lat, lon))

    /**
     * Shared 280-byte composer for any MEET/PIN last line: trims the sentence, cuts it on extended
     * grapheme-cluster boundaries, appends U+2026, and never truncates [line]. Empty sentence means
     * the line alone (no leading newline). PIN-1 (docs/spec/PIN-1.md §3) reuses this verbatim.
     */
    fun composeMessage(sentence: String, line: String): MeetFormatResult {
        var text = sentence.trim()
        val budget = MeetLinkConstants.MAX_MESSAGE_BYTES - utf8Length(line) - 1 // 1 byte for '\n'
        var truncated = false
        if (utf8Length(text) > budget) {
            truncated = true
            val room = budget - utf8Length(MeetLinkConstants.ELLIPSIS)
            val sb = StringBuilder()
            var usedBytes = 0
            for (cluster in splitGraphemeClusters(text)) {
                val cBytes = utf8Length(cluster)
                if (usedBytes + cBytes > room) break
                sb.append(cluster)
                usedBytes += cBytes
            }
            text = sb.toString().trimEnd() + MeetLinkConstants.ELLIPSIS
        }
        val message = if (text.isEmpty()) line else "$text\n$line"
        return MeetFormatResult(
            message = message,
            truncated = truncated,
            bytes = utf8Length(message),
        )
    }

    /**
     * Parses a received MSG text. Returns [ParsedMeetLink] ONLY when the LAST line strictly
     * matches the format AND lies inside the festival bbox; otherwise returns `null`.
     */
    fun parseMessage(text: String): ParsedMeetLink? {
        val cut = text.lastIndexOf('\n')
        val last = if (cut < 0) text else text.substring(cut + 1)
        val match = LINE_RE.matchEntire(last) ?: return null
        val poiId = match.groupValues[1]
        val latS = match.groupValues[2]
        val lonS = match.groupValues[3]
        if (!COORD_RE.matches(latS) || !COORD_RE.matches(lonS)) return null
        val lat = latS.toDoubleOrNull() ?: return null
        val lon = lonS.toDoubleOrNull() ?: return null
        if (!inBounds(lat, lon)) return null
        val sentence = if (cut < 0) "" else text.substring(0, cut).trimEnd()
        return ParsedMeetLink(
            sentence = sentence,
            poiId = poiId,
            lat = latS,
            lon = lonS,
        )
    }

    /**
     * Extended grapheme cluster splitter keeping ZWJ emoji sequences (e.g. 👨‍👩‍👧),
     * variation selectors (U+FE0F/U+FE0E), skin-tone modifiers (U+1F3FB..U+1F3FF),
     * and combining marks intact across all JVM 17 / Android API 26+ runtimes.
     */
    internal fun splitGraphemeClusters(text: String): List<String> {
        if (text.isEmpty()) return emptyList()
        val bi = BreakIterator.getCharacterInstance(Locale.US)
        bi.setText(text)
        val raw = ArrayList<String>()
        var start = bi.first()
        var end = bi.next()
        while (end != BreakIterator.DONE) {
            raw.add(text.substring(start, end))
            start = end
            end = bi.next()
        }
        // Merge ZWJ-joined emoji sequences and trailing modifiers if BreakIterator split them.
        val merged = ArrayList<String>(raw.size)
        var i = 0
        while (i < raw.size) {
            val sb = StringBuilder(raw[i])
            while (i + 1 < raw.size) {
                val cur = sb.toString()
                val next = raw[i + 1]
                val curEndsWithZwj = cur.endsWith('\u200D')
                val nextStartsWithExtender = startsWithClusterExtender(next)
                if (curEndsWithZwj || nextStartsWithExtender) {
                    sb.append(next)
                    i += 1
                } else {
                    break
                }
            }
            merged.add(sb.toString())
            i += 1
        }
        return merged
    }

    private fun startsWithClusterExtender(s: String): Boolean {
        if (s.isEmpty()) return false
        val cp = s.codePointAt(0)
        return cp == 0x200D || // ZWJ
            cp == 0xFE0F || // VS16
            cp == 0xFE0E || // VS15
            cp == 0x20E3 || // Combining enclosing keycap
            cp in 0x1F3FB..0x1F3FF || // Emoji skin tone modifiers
            cp in 0xE0020..0xE007F // Tag characters (subdivision flags)
    }
}
