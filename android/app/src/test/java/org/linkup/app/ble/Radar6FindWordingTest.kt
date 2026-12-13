package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.linkup.app.protocol.LocFuse
import org.linkup.app.protocol.RssiEst

/**
 * LOC-FUSE + LOC-RSSI-EST C2 display decisions shared by the friend card and the Find overlay:
 * the method badge, the imprecise/lists-only hints, and the body-turn progress/cone wording.
 */
class Radar6FindWordingTest {
    @Test
    fun pointBadgeNamesTheFusedMethods() {
        val hints = radar6SourceHints(listOf("ble", "net", "rssi"), imprecise = false, isListEntry = false)!!
        assertEquals("GPS · NET · RSSI", hints.label)
        assertNull(hints.detail)
    }

    @Test
    fun pointShowsImpreciseHintOnlyWhenTheFusedFixIsImprecise() {
        val precise = radar6SourceHints(listOf("ble", "net"), imprecise = false, isListEntry = false)!!
        assertNull(precise.detail)

        val imprecise = radar6SourceHints(listOf("ble", "rssi"), imprecise = true, isListEntry = false)!!
        assertEquals("GPS · RSSI", imprecise.label)
        assertEquals(IMPRECISE_LOCATION_HINT, imprecise.detail)
    }

    @Test
    fun listEntryKeepsRssiOnlyAndNeverClaimsAConflict() {
        val rssiOnly = radar6SourceHints(listOf(LocFuse.SOURCE_RSSI), imprecise = true, isListEntry = true)!!
        assertEquals("RSSI", rssiOnly.label)
        assertEquals("RSSI only", rssiOnly.detail)

        val netOnly = radar6SourceHints(listOf(LocFuse.SOURCE_NET), imprecise = true, isListEntry = true)!!
        assertEquals("NET", netOnly.label)
        assertNull("list entries have no conflict flag", netOnly.detail)
    }

    @Test
    fun emptySourcesHideTheBadge() {
        assertNull(radar6SourceHints(emptyList(), imprecise = false, isListEntry = false))
        assertNull(radar6SourceHints(emptyList(), imprecise = false, isListEntry = true))
    }

    @Test
    fun turnProgressTextCountsSamplesAndCoverage() {
        assertEquals(
            "Keep turning: 12/18 samples, 240° covered",
            radar6TurnProgressText(Radar6TurnProgress(samples = 12, targetSamples = 18, coverageDeg = 240.0)),
        )
        assertEquals(
            "Keep turning: 18/18 samples, 360° covered",
            radar6TurnProgressText(Radar6TurnProgress(samples = 25, targetSamples = 18, coverageDeg = 400.0)),
        )
    }

    @Test
    fun turnBearingTextIsAConeNotAPosition() {
        val estimate = RssiEst.TurnEstimate(
            bearingDeg = 90.0,
            spreadDeg = 42.5,
            samplesUsed = 12,
            coverageDeg = 360.0,
            contrastDb = 24.0,
        )
        assertEquals("Direction ±43° from the body turn", radar6TurnBearingText(estimate))
    }
}
