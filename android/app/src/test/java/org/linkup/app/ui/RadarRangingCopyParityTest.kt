package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.radar.RadarSurfacePolicy
import org.linkup.app.radar.RangingCapability
import org.linkup.app.radar.RangingSource
import java.io.File

/**
 * RADAR-CAPABILITY-GATE (`7043b388`), spec item 3 + the acceptance list: the Settings "Radar & Find"
 * row must state what THIS phone can actually do, and the copy must be the same on both platforms.
 *
 * Three things are pinned here:
 * 1. the exact sentence shipped on Android, character for character (all three capability classes);
 * 2. parity with iOS `ios/LinkUp/Models/ReleaseWording.swift` (`RadarRangingCopy`), read out of the
 *    repo so the claim cannot rot into an assumption — the same technique as
 *    `RestrictedCopyParityTest`;
 * 3. that the row never carries device-identifying text (spec item 4): no model names, no ids, no
 *    radio units, no digits at all.
 */
class RadarRangingCopyParityTest {

    // MARK: - 1. The shipped Android sentences

    private val expectedNone =
        "This phone has no UWB or Wi-Fi ranging: friend direction is unavailable. Distances are estimates."

    private val expectedDistanceOnly =
        "This phone can measure distance to a friend over Wi-Fi, but not direction: the radar shows who " +
            "is nearby and never draws an arrow. Distances are estimates."

    private val expectedDirection =
        "This phone supports UWB ranging: the radar can show distance and direction for a friend whose " +
            "phone supports it too. Distances are estimates."

    private fun capability(vararg sources: RangingSource) =
        RangingCapability(sources = sources.toSet(), apiLevel = 34)

    @Test
    fun everyCapabilityClassHasItsOwnSentence() {
        assertEquals(
            expectedNone,
            ReleaseWording.radarRangingDetail(RangingCapability.NONE),
        )
        assertEquals(
            expectedDistanceOnly,
            ReleaseWording.radarRangingDetail(capability(RangingSource.WifiNanRtt)),
        )
        assertEquals(
            expectedDistanceOnly,
            ReleaseWording.radarRangingDetail(capability(RangingSource.BleChannelSounding)),
        )
        assertEquals(
            expectedDirection,
            ReleaseWording.radarRangingDetail(capability(RangingSource.Uwb)),
        )
        assertEquals(expectedDirection, ReleaseWording.RADAR_RANGING_DIRECTION)
        assertEquals(expectedNone, ReleaseWording.RADAR_RANGING_NONE)
        assertEquals(expectedDistanceOnly, ReleaseWording.RADAR_RANGING_DISTANCE_ONLY)
    }

    @Test
    fun theRowSitsUnderRadarAndFindAndSaysWhyTheFeatureIsMissing() {
        assertEquals("Radar & Find", ReleaseWording.RADAR_RANGING_SECTION)
        assertEquals("Friend direction", ReleaseWording.RADAR_RANGING_ROW)
        // The reason is in the sentence itself: the user does not have to guess why there is no radar.
        val unavailable = ReleaseWording.radarRangingDetail(RangingCapability.NONE)
        assertTrue(unavailable.contains("friend direction is unavailable"))
        assertTrue(unavailable.contains("Distances are estimates"))
        // And it appears exactly when the surface is hidden, never when it is offered.
        assertFalse(
            RadarSurfacePolicy.evaluate(capability(RangingSource.Uwb)).hidesRadar,
        )
        assertTrue(RadarSurfacePolicy.evaluate(RangingCapability.NONE).hidesRadar)
    }

    // MARK: - 2. Parity with the iOS source of truth

    @Test
    fun iosShipsTheSameFourStrings() {
        val ios = iosRadarRangingCopy()
        assertEquals(ReleaseWording.RADAR_RANGING_SECTION, ios.getValue("section"))
        assertEquals(ReleaseWording.RADAR_RANGING_ROW, ios.getValue("row"))
        assertEquals(expectedNone, ios.getValue("none"))
        assertEquals(expectedDistanceOnly, ios.getValue("distanceOnly"))
        assertEquals(expectedDirection, ios.getValue("direction"))
        assertEquals(ReleaseWording.RADAR_RANGING_NONE_HINT, ios.getValue("noneHint"))
    }

    // MARK: - 3. No device-identifying text

    @Test
    fun theCopyNeverIdentifiesTheDevice() {
        val strings = listOf(
            ReleaseWording.RADAR_RANGING_SECTION,
            ReleaseWording.RADAR_RANGING_ROW,
            ReleaseWording.RADAR_RANGING_NONE,
            ReleaseWording.RADAR_RANGING_DISTANCE_ONLY,
            ReleaseWording.RADAR_RANGING_DIRECTION,
            ReleaseWording.RADAR_RANGING_NONE_HINT,
        )
        val banned = listOf(
            "SM-", "Galaxy", "Pixel", "android.", "android/", "com.", "Build.", "SDK", "API ",
            "MAC", "serial", "IMEI", "android_id", "UDID", "BSSID", "SSID", "dBm", "MHz",
            "A36", "model",
        )
        for (s in strings) {
            for (term in banned) {
                assertFalse(
                    "the Settings radar row must not contain device-identifying text '$term': $s",
                    s.contains(term, ignoreCase = true),
                )
            }
            // Not a single digit: no API level, no model number, no measured value.
            assertFalse("no digits in the radar row: $s", s.any { it.isDigit() })
        }
    }

    // MARK: - Reading the iOS source of truth

    private fun iosRadarRangingCopy(): Map<String, String> {
        val candidates = listOf(
            File("../../ios/LinkUp/Models/ReleaseWording.swift"),
            File("../ios/LinkUp/Models/ReleaseWording.swift"),
            File("ios/LinkUp/Models/ReleaseWording.swift"),
        )
        val file = candidates.firstOrNull { it.isFile }
            ?: throw AssertionError(
                "iOS source of truth not found; looked in: " + candidates.joinToString { it.absolutePath },
            )
        val text = file.readText()
        val block = text.substringAfter("enum RadarRangingCopy {", missingDelimiterValue = "")
        assertTrue("iOS RadarRangingCopy block is missing", block.isNotEmpty())
        val body = block.substringBefore("\n    }")
        val keys = listOf("section", "row", "none", "distanceOnly", "direction", "noneHint")
        return keys.associateWith { key ->
            val match = Regex(
                "static let ${Regex.escape(key)}\\s*=\\s*\"([^\"]*)\"",
                setOf(RegexOption.DOT_MATCHES_ALL),
            ).find(body)
                ?: throw AssertionError("iOS RadarRangingCopy.$key is missing or not a plain string")
            match.groupValues[1]
        }
    }
}
