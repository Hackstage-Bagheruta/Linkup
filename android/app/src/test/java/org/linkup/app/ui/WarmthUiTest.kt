package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.linkup.app.protocol.FindWarmth
import org.linkup.app.protocol.Trend
import org.linkup.app.protocol.WarmthLevel
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * FIND-WARMTH UI (d4b9c76f) without Robolectric: the level title/colour mapping, the secondary
 * trend arrow, the field-bug replay (1.5 m + noisy RSSI must stay VERY_HOT) and the tracker reset
 * that starts a new 6 s trend warm-up.
 */
class WarmthUiTest {

    @Test
    fun labelsMatchTheIosCopy() {
        assertEquals("Very hot", WarmthUi.label(WarmthLevel.VERY_HOT))
        assertEquals("Hot", WarmthUi.label(WarmthLevel.HOT))
        assertEquals("Warm", WarmthUi.label(WarmthLevel.WARM))
        assertEquals("Cool", WarmthUi.label(WarmthLevel.COOL))
        assertEquals("Cold", WarmthUi.label(WarmthLevel.COLD))
        assertEquals("Searching\u2026", WarmthUi.label(null))
    }

    @Test
    fun levelColorsFollowTheRedToBlueScaleAndAreDistinct() {
        assertEquals(0xFFFF453A.toInt(), WarmthUi.color(WarmthLevel.VERY_HOT))
        assertEquals(0xFFFF9F0A.toInt(), WarmthUi.color(WarmthLevel.HOT))
        assertEquals(0xFFFFD60A.toInt(), WarmthUi.color(WarmthLevel.WARM))
        assertEquals(0xFF30B0C7.toInt(), WarmthUi.color(WarmthLevel.COOL))
        assertEquals(0xFF0A84FF.toInt(), WarmthUi.color(WarmthLevel.COLD))
        assertNull("no estimate has no level colour", WarmthUi.color(null))

        val colors = WarmthLevel.values().map { WarmthUi.color(it) }
        assertEquals("one distinct colour per level", colors.size, colors.toSet().size)
    }

    @Test
    fun trendIsOnlyASecondaryArrow() {
        assertEquals("\u2193", WarmthUi.trendArrow(Trend.CLOSER))
        assertEquals("\u2191", WarmthUi.trendArrow(Trend.FARTHER))
        assertNull(WarmthUi.trendArrow(Trend.NONE))
        assertNull(WarmthUi.trendArrow(null))
        assertEquals("Getting closer", WarmthUi.trendDescription(Trend.CLOSER))
        assertEquals("Getting farther", WarmthUi.trendDescription(Trend.FARTHER))
    }

    @Test
    fun oneAndAHalfMetresIsVeryHotEvenWithNoisyRssi() {
        val find = FindWarmth()
        val noisyRssi = doubleArrayOf(-70.0, -66.0, -74.0, -68.0, -72.0, -66.0, -74.0, -70.0)
        for ((second, rssi) in noisyRssi.withIndex()) {
            val state = find.update(second.toDouble(), distanceM = 1.5, rssiDbm = rssi)
            assertEquals("t=${second}s level", WarmthLevel.VERY_HOT, state.level)
            assertEquals("Very hot", WarmthUi.label(state.level))
            assertEquals(LinkUpTheme.warmthVeryHot, WarmthUi.color(state.level))
        }
    }

    @Test
    fun resetStartsANewFindSessionWithAFreshWarmup() {
        val find = FindWarmth(medianWindowSec = 0.0)
        // Old session: warmed up, so the 3 dB / 4 s RSSI trend appears.
        find.update(0.0, 12.0, -80.0)
        val warmed = find.update(8.0, 12.0, -70.0)
        assertEquals(Trend.CLOSER, warmed.trend)

        // New Find start: no arrow during the first 6 s (inclusive) after the reset.
        find.reset()
        val first = find.update(100.0, 12.0, -80.0)
        assertEquals(WarmthLevel.WARM, first.level)
        assertFalse("first distance after reset is established, not a change", first.changed)
        val fourSecondsIn = find.update(104.0, 12.0, -60.0)
        assertEquals("no arrow before the 6 s warm-up", Trend.NONE, fourSecondsIn.trend)
        val warmedAgain = find.update(107.0, 12.0, -50.0)
        assertEquals("startedAt restarts at the reset", Trend.CLOSER, warmedAgain.trend)
    }

    @Test
    fun newFindStartResetsTheLevelAndDoesNotEmitAChangeHaptic() {
        val find = FindWarmth(medianWindowSec = 0.0)
        find.update(0.0, 1.5)
        find.update(1.0, 1.5)
        assertEquals(WarmthLevel.VERY_HOT, find.update(2.0, 1.5).level)

        find.reset()
        val afterReset = find.update(20.0, 60.0)
        assertEquals(WarmthLevel.COLD, afterReset.level)
        assertFalse("the first level of a new Find is not a level change", afterReset.changed)
    }
}
