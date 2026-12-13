package org.linkup.app.radar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * RADAR-CAPABILITY-GATE (`7043b388`): the radar/Find surface is gated on what the probe found.
 *
 * The rule under test (spec item 2, and `docs/spec/UWB-CAPABILITY.md` §3): no ranging source ⇒ the
 * radar surface is ABSENT — hidden, not merely disabled — and the plain-language reason is what the
 * user gets instead. A phone that can range but not measure an angle keeps the surface and never
 * draws an arrow.
 */
class RadarSurfacePolicyTest {

    private fun capability(vararg sources: RangingSource, apiLevel: Int = 34) =
        RangingCapability(
            sources = sources.toSet(),
            apiLevel = apiLevel,
            permission = RangingPermission.Unknown,
        )

    @Test
    fun theRadarSurfaceIsAbsentWhenNoSourceExists() {
        val surface = RadarSurfacePolicy.evaluate(RangingCapability.NONE)
        assertFalse("no source ⇒ no radar entry", surface.showRadarSurface)
        assertFalse("no source ⇒ no Find arrow", surface.showDirectionArrow)
        assertTrue("the radar must be hidden, not disabled", surface.hidesRadar)
    }

    @Test
    fun theA36CombinationHidesTheRadar() {
        // wifi.aware, no wifi.rtt, no UWB — the phone this task was filed for.
        val a36 = RangingCapabilityProbe(
            apiLevel = 34,
            hasSystemFeature = { it == RangingCapabilityProbe.FEATURE_WIFI_AWARE },
            wifiRttAvailable = { false },
        ).probe()
        val surface = RadarSurfacePolicy.evaluate(a36)
        assertFalse(surface.showRadarSurface)
        assertFalse(surface.showDirectionArrow)
    }

    @Test
    fun uwbKeepsTheRadarAndTheArrow() {
        val surface = RadarSurfacePolicy.evaluate(capability(RangingSource.Uwb))
        assertTrue(surface.showRadarSurface)
        assertTrue(surface.showDirectionArrow)
        assertFalse(surface.hidesRadar)
    }

    @Test
    fun wifiNanRttKeepsTheRadarButNotTheArrow() {
        val surface = RadarSurfacePolicy.evaluate(capability(RangingSource.WifiNanRtt))
        assertTrue(surface.showRadarSurface)
        // Distance only: "a device that can range but not find direction shows distance only".
        assertFalse(surface.showDirectionArrow)
    }

    @Test
    fun bleChannelSoundingAloneKeepsTheRadarButNotTheArrow() {
        val surface = RadarSurfacePolicy.evaluate(capability(RangingSource.BleChannelSounding))
        assertTrue(surface.showRadarSurface)
        assertFalse(surface.showDirectionArrow)
    }

    @Test
    fun anySourceThatMeasuresAnAngleUnlocksTheArrow() {
        val surface = RadarSurfacePolicy.evaluate(
            capability(RangingSource.WifiNanRtt, RangingSource.Uwb),
        )
        assertTrue(surface.showRadarSurface)
        assertTrue(surface.showDirectionArrow)
    }

    @Test
    fun theReasonForTheMissingSurfaceIsTheSettingsSentence() {
        // The same sentence in Settings and in the radar tab: the user can always find out WHY.
        val detail = org.linkup.app.ui.ReleaseWording.radarRangingDetail(RangingCapability.NONE)
        assertEquals(org.linkup.app.ui.ReleaseWording.RADAR_RANGING_NONE, detail)
        assertTrue(detail.contains("no UWB or Wi-Fi ranging"))
        assertTrue(detail.contains("Distances are estimates"))
    }
}
