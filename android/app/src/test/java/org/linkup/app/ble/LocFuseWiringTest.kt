package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.LocFuse
import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6Plot

/**
 * LOC-FUSE wiring helpers: which methods become the fused source list, when the fix is "imprecise",
 * the card badge label, and the r6 DTO carrying the sources. Pure JUnit, no Android, and
 * deliberately NOT a second replay of the 41 core vectors (LocFuseTest/RssiEstTest own those).
 */
class LocFuseWiringTest {
    private fun ble(atSec: Double = 996.0) = LocFuse.Source("ble", 43.96585, 28.64305, 6.0, atSec)
    private fun net(atSec: Double = 980.0) = LocFuse.Source("net", 43.96585, 28.64305, 10.0, atSec)
    private fun rssi(atSec: Double = 998.0) = LocFuse.Source("rssi", 43.96585, 28.64305, 12.0, atSec)

    @Test
    fun sourcesAreCollectedInBleNetRssiOrderAndSkipsMissingMethods() {
        val all = collectLocFuseSources(ble(), net(), rssi())
        assertEquals(listOf("ble", "net", "rssi"), all.map { it.source })

        assertEquals(listOf("net"), collectLocFuseSources(null, net(), null).map { it.source })
        assertEquals(listOf("ble", "rssi"), collectLocFuseSources(ble(), null, rssi()).map { it.source })
        assertTrue(collectLocFuseSources(null, null, null).isEmpty())
    }

    @Test
    fun fusedUsedSetIsTheBadgeSourceList() {
        val now = 1000.0
        val consulted = collectLocFuseSources(ble(), net(), null)
        val fused = LocFuse.fuseLocations(consulted, now)!!

        assertEquals(listOf("ble", "net"), fused.used)
        assertEquals(fused.used, locFuseMethodKeys(fused, consulted))
        assertEquals(listOf("ble", "net"), locFuseMethodKeys(fused, emptyList()))
    }

    @Test
    fun noFusedFixFallsBackToTheConsultedMethods() {
        val consulted = collectLocFuseSources(ble(), null, null)
        assertNull(LocFuse.fuseLocations(collectLocFuseSources(null, null, null), 1000.0))
        assertNull(LocFuse.fuseLocations(emptyList(), 1000.0))
        assertEquals(listOf("ble"), locFuseMethodKeys(null, consulted))
        assertTrue(locFuseMethodKeys(null, emptyList()).isEmpty())
    }

    @Test
    fun impreciseIsConflictOrRssiOnly() {
        assertFalse("no fix is not a fix", locFuseImprecise(null))

        val rssiOnly = LocFuse.fuseLocations(collectLocFuseSources(null, null, rssi()), 1000.0)!!
        assertEquals(listOf("rssi"), rssiOnly.used)
        assertTrue("RSSI alone is a guess", locFuseImprecise(rssiOnly))

        val agreeing = LocFuse.fuseLocations(collectLocFuseSources(ble(), net(), null), 1000.0)!!
        assertFalse(agreeing.conflict)
        assertFalse("two corroborating methods are precise", locFuseImprecise(agreeing))

        // ~100 m apart at 5 m accuracy: outside the 2.5 * sqrt(5^2 + 5^2) gate -> conflict.
        val contradictory = LocFuse.fuseLocations(
            listOf(
                LocFuse.Source("ble", 43.96585, 28.64305, 5.0, 997.0),
                LocFuse.Source("rssi", 43.96585, 28.644298, 5.0, 998.0),
            ),
            1000.0,
        )!!
        assertTrue(contradictory.conflict)
        assertTrue("a conflict is imprecise", locFuseImprecise(contradictory))
    }

    @Test
    fun badgeLabelReadsGpsNetRssi() {
        assertEquals("GPS · NET · RSSI", locFuseSourcesLabel(listOf("ble", "net", "rssi")))
        assertEquals("GPS", locFuseSourcesLabel(listOf("ble")))
        assertEquals("", locFuseSourcesLabel(emptyList()))
        assertEquals("UWB", locFuseSourcesLabel(listOf("uwb")))
    }

    @Test
    fun pointDtoCarriesSourcesAndKeepsGeometry() {
        val dto = point().toRadar6Point("aa11", "Ada", sources = listOf("ble", "net"))
        assertEquals(listOf("ble", "net"), dto.sources)
        assertEquals(45.0, dto.bearingDeg, 0.0)
        assertEquals(10.0, dto.distanceM, 0.0)
        assertEquals(10.0, dto.trueDistanceM, 0.0)
        assertEquals(7.81025, dto.haloM, 0.0)
        assertEquals("10 m", dto.label)
        assertEquals("exact", dto.labelKind)
        assertFalse(dto.clamped)
        assertEquals(Radar6.RANGES_M.first(), dto.rangeM)
        assertTrue("default stays empty for old callers", point().toRadar6Point("bb", "Bo").sources.isEmpty())
    }

    @Test
    fun listEntryDtoCarriesSources() {
        val entry = Radar6Plot.ListEntry(12.0, "Nearby, no direction (~12 m)")
            .toRadar6ListEntry("cc22", "Cy", sources = listOf("rssi"))
        assertEquals(listOf("rssi"), entry.sources)
        assertEquals(12.0, entry.rssiDistanceM!!, 0.0)
        assertEquals("Nearby, no direction (~12 m)", entry.label)
        assertTrue(Radar6Plot.ListEntry(null, "Nearby, no direction").toRadar6ListEntry("dd", "Di").sources.isEmpty())
    }

    private fun point(): Radar6Plot.Point = Radar6Plot.Point(
        bearingDeg = 45.0,
        bearingKnown = true,
        distanceM = 10.0,
        trueDistanceM = 10.0,
        haloM = 7.81025,
        label = "10 m",
        labelKind = "exact",
        clamped = false,
        rangeM = null,
        own = Radar6.SmoothedFix(lat = 1.0, lon = 2.0, accuracyM = 5.0, samples = 1, reset = false),
        peer = Radar6.SmoothedFix(lat = 1.0, lon = 2.0, accuracyM = 6.0, samples = 1, reset = false),
    )
}
