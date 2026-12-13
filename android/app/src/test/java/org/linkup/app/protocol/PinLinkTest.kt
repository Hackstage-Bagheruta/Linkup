package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import kotlin.math.abs

/**
 * PIN-1 Android: replays every group of `core/meet/traces/pin_vectors.json` through
 * [PinLinkCodec]. The vectors are generated from `core/meet/pin_link.mjs`, so this is the port's
 * contract, not a second opinion: format, format_errors, parse, status, rounding, guidance.
 */
class PinLinkTest {

    @Before
    fun loadVenues() {
        val file = firstFile("fixtures/map/venues.json")
        ReportConstants.loadVenueBoundsFromJson(file.readText(Charsets.UTF_8))
    }

    private fun firstFile(relative: String): File {
        val candidates = listOf(File("../../$relative"), File("../$relative"), File(relative))
        return candidates.firstOrNull { it.isFile }
            ?: error("Could not locate $relative from ${File(".").absolutePath}")
    }

    private fun vectors(): JSONObject = JSONObject(
        firstFile("core/meet/traces/pin_vectors.json").readText(Charsets.UTF_8),
    )

    private fun optDouble(obj: JSONObject, key: String): Double? =
        if (!obj.has(key) || obj.isNull(key)) null else obj.getDouble(key)

    private fun near(got: Double?, want: Double?, what: String) {
        if (want == null) {
            assertNull(what, got)
            return
        }
        assertTrue("$what: expected $want, got $got", got != null && abs(got - want) <= 1e-9)
    }

    private fun fix(obj: JSONObject): PinFix = PinFix(
        lat = optDouble(obj, "lat") ?: Double.NaN,
        lon = optDouble(obj, "lon") ?: Double.NaN,
        accM = optDouble(obj, "accM") ?: Double.NaN,
        t = optDouble(obj, "t") ?: Double.NaN,
    )

    private fun pin(obj: JSONObject): ParsedPin = ParsedPin(
        sentence = "",
        lat = obj.getString("lat"),
        lon = obj.getString("lon"),
        acc = obj.getInt("acc"),
        t = obj.getLong("t"),
        venueId = null,
    )

    @Test
    fun constantsMatchTheReference() {
        val c = vectors().getJSONObject("constants")
        assertEquals(c.getString("pin_scheme"), PinConstants.PIN_SCHEME)
        assertEquals(c.getString("request_line"), PinConstants.REQUEST_LINE)
        assertEquals(c.getString("decline_line"), PinConstants.DECLINE_LINE)
        assertEquals(c.getInt("max_message_bytes"), PinConstants.MAX_MESSAGE_BYTES)
        assertEquals(c.getInt("min_acc_m"), PinConstants.MIN_ACC_M)
        assertEquals(c.getInt("max_acc_m"), PinConstants.MAX_ACC_M)
        assertEquals(c.getLong("max_t"), PinConstants.MAX_T)
        assertEquals(c.getLong("ttl_sec"), PinConstants.TTL_SEC)
        assertEquals(c.getLong("future_skew_sec"), PinConstants.FUTURE_SKEW_SEC)
        assertEquals(c.getDouble("arrived_m"), PinConstants.ARRIVED_M, 0.0)
        assertEquals(c.getDouble("ble_handoff_m"), PinConstants.BLE_HANDOFF_M, 0.0)
    }

    @Test
    fun everyFormatVectorMatches() {
        val cases = vectors().getJSONArray("format")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected")
            val sentence = input.optString("sentence", "")
            val result = when (input.getString("kind")) {
                "pin" -> PinLinkCodec.formatPinMessage(sentence, fix(input.getJSONObject("fix")), input.getDouble("now"))
                "request" -> PinLinkCodec.formatRequestMessage(sentence)
                "decline" -> PinLinkCodec.formatDeclineMessage(sentence)
                else -> error("$id: unknown kind")
            }
            assertEquals("$id.message", expected.getString("message"), result.message)
            assertEquals("$id.bytes", expected.getInt("bytes"), result.bytes)
            assertEquals("$id.truncated", expected.getBoolean("truncated"), result.truncated)
        }
    }

    @Test
    fun everyFormatErrorMatches() {
        val cases = vectors().getJSONArray("format_errors")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected").getString("error")
            val error = try {
                PinLinkCodec.formatPinLine(fix(input.getJSONObject("fix")), input.getDouble("now"))
                null
            } catch (e: PinLinkException) {
                e.code
            }
            assertEquals("$id error", expected, error)
        }
    }

    @Test
    fun everyParseVectorMatches() {
        val cases = vectors().getJSONArray("parse")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val expected = c.getJSONObject("expected")
            val parsed = PinLinkCodec.parsePinMessage(c.getString("text"))
            if (!expected.getBoolean("card")) {
                assertNull("$id must not be a card", parsed)
                continue
            }
            assertTrue("$id must be a card", parsed != null)
            when (expected.getString("kind")) {
                "pin" -> {
                    val p = (parsed as ParsedPinMessage.Pin).value
                    assertEquals("$id.sentence", expected.getString("sentence"), p.sentence)
                    assertEquals("$id.lat", expected.getString("lat"), p.lat)
                    assertEquals("$id.lon", expected.getString("lon"), p.lon)
                    assertEquals("$id.acc", expected.getInt("acc"), p.acc)
                    assertEquals("$id.t", expected.getLong("t"), p.t)
                    assertEquals("$id.venueId", expected.getString("venueId"), p.venueId)
                }
                "request" -> assertEquals(
                    "$id.sentence",
                    expected.getString("sentence"),
                    (parsed as ParsedPinMessage.Request).sentence,
                )
                "decline" -> assertEquals(
                    "$id.sentence",
                    expected.getString("sentence"),
                    (parsed as ParsedPinMessage.Decline).sentence,
                )
                else -> error("$id: unknown kind")
            }
        }
    }

    @Test
    fun everyStatusVectorMatches() {
        val cases = vectors().getJSONArray("status")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val input = c.getJSONObject("input")
            val status = PinLinkCodec.pinStatus(input.getLong("t"), input.getDouble("now"))
            assertEquals(c.getString("id"), c.getJSONObject("expected").getString("status"), status.wire)
        }
    }

    @Test
    fun everyRoundingVectorMatches() {
        val cases = vectors().getJSONArray("rounding")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected")
            when (c.getString("fn")) {
                "distance" -> {
                    val rounded = PinLinkCodec.roundDistanceM(input.getDouble("d"))
                    assertEquals("$id.distanceM", expected.getInt("distanceM"), rounded)
                    assertEquals("$id.text", expected.getString("text"), PinLinkCodec.formatDistance(rounded))
                }
                "bearing" -> near(
                    PinLinkCodec.roundBearingDeg(input.getDouble("b")),
                    expected.getDouble("bearingDeg"),
                    "$id.bearingDeg",
                )
                "arrived" -> assertEquals(
                    "$id.arrived",
                    expected.getBoolean("arrived"),
                    PinLinkCodec.isArrived(input.getDouble("d")),
                )
                "ble_close" -> {
                    assertEquals(
                        "$id.arrived",
                        expected.getBoolean("arrived"),
                        PinLinkCodec.isArrived(input.getDouble("d")),
                    )
                    assertEquals(
                        "$id.bleCloseRange",
                        expected.getBoolean("bleCloseRange"),
                        PinLinkCodec.isBleClose(input.getDouble("d")),
                    )
                }
                else -> error("$id: unknown rounding fn")
            }
        }
    }

    @Test
    fun everyGuidanceVectorMatches() {
        val cases = vectors().getJSONArray("guidance")
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val id = c.getString("id")
            val input = c.getJSONObject("input")
            val expected = c.getJSONObject("expected")
            val pinJson = if (input.has("pin") && !input.isNull("pin")) input.getJSONObject("pin") else null
            val out = PinLinkCodec.pinGuidance(
                ownLat = optDouble(input, "ownLat"),
                ownLon = optDouble(input, "ownLon"),
                ownAccM = optDouble(input, "ownAccM"),
                pin = pinJson?.let { pin(it) },
                now = optDouble(input, "now") ?: Double.NaN,
            )
            assertEquals("$id.state", expected.getString("state"), out.state.wire)
            near(out.bearingDeg, optDouble(expected, "bearingDeg"), "$id.bearingDeg")
            if (!expected.has("distanceM") || expected.isNull("distanceM")) {
                assertNull("$id.distanceM", out.distanceM)
            } else {
                assertEquals("$id.distanceM", expected.getInt("distanceM"), out.distanceM)
            }
            if (expected.has("bleCloseRange")) {
                assertEquals("$id.bleCloseRange", expected.getBoolean("bleCloseRange"), out.bleCloseRange)
            }
            assertEquals("$id.label", expected.getString("label"), out.label)
        }
    }
}
