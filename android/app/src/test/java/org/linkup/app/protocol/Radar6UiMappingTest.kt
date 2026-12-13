package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.Radar6ListEntry
import org.linkup.app.ble.Radar6Point
import org.linkup.app.ble.Radar6RadarData
import org.linkup.app.ble.canvasPoints
import org.linkup.app.ble.mapRadar6List
import org.linkup.app.ble.mapRadar6Points
import org.linkup.app.ble.toRadar6ListEntry
import org.linkup.app.ble.toRadar6Point

/**
 * RADAR-6 Phase 2 UI mapping: pure conversion from the r6 model into the bridge DTOs the radar
 * and Find overlay draw, and back into the canvas' model points. No Android, no Robolectric.
 */
class Radar6UiMappingTest {
    private fun smoothed(lat: Double = 43.96585, accuracyM: Double = 5.0): Radar6.SmoothedFix =
        Radar6.SmoothedFix(lat = lat, lon = 28.64305, accuracyM = accuracyM, samples = 3, reset = false)

    private fun point(
        bearingDeg: Double = 45.0,
        distanceM: Double = 60.0,
        trueDistanceM: Double = 60.0,
        haloM: Double = 7.887331614684398,
        label: String = "60 m",
        labelKind: String = "exact",
        clamped: Boolean = false,
        rangeM: Int? = 100,
        bearingKnown: Boolean = true,
    ): Radar6Plot.Point = Radar6Plot.Point(
        bearingDeg = bearingDeg,
        bearingKnown = bearingKnown,
        distanceM = distanceM,
        trueDistanceM = trueDistanceM,
        haloM = haloM,
        label = label,
        labelKind = labelKind,
        clamped = clamped,
        rangeM = rangeM,
        own = smoothed(),
        peer = smoothed(accuracyM = 6.1),
    )

    @Test
    fun pointMapsEveryDisplayField() {
        val model = point(clamped = true, distanceM = 25.0, trueDistanceM = 60.0, rangeM = 25)
        val dto = model.toRadar6Point(peerIdHex = "a1a1a1a1a1a1a1a1", name = "Ana")

        assertEquals("a1a1a1a1a1a1a1a1", dto.peerIdHex)
        assertEquals("Ana", dto.name)
        assertEquals(45.0, dto.bearingDeg, 0.0)
        assertEquals(25.0, dto.distanceM, 0.0)
        assertEquals(60.0, dto.trueDistanceM, 0.0)
        assertEquals(model.haloM, dto.haloM, 0.0)
        assertEquals("60 m", dto.label)
        assertEquals("exact", dto.labelKind)
        assertTrue(dto.clamped)
        assertEquals(25, dto.rangeM)
    }

    @Test
    fun pointWithoutARangeUsesTheRadarFallback() {
        val dto = point(rangeM = null).toRadar6Point("b2b2b2b2b2b2b2b2", "Bob", fallbackRangeM = 250)
        assertEquals(250, dto.rangeM)
    }

    @Test
    fun listEntryKeepsItsDistanceAndLabel() {
        val dto = Radar6Plot.ListEntry(distanceM = 12.0, label = "Nearby, no direction (~12 m)")
            .toRadar6ListEntry("c3c3c3c3c3c3c3c3", "Cora")
        assertEquals("c3c3c3c3c3c3c3c3", dto.peerIdHex)
        assertEquals("Cora", dto.name)
        assertEquals(12.0, dto.rssiDistanceM!!, 0.0)
        assertEquals("Nearby, no direction (~12 m)", dto.label)
    }

    @Test
    fun listEntryWithoutRssiDistanceStaysNull() {
        val dto = Radar6Plot.ListEntry(distanceM = null, label = "Nearby, no direction")
            .toRadar6ListEntry("d4d4d4d4d4d4d4d4", "Dan")
        assertNull(dto.rssiDistanceM)
    }

    @Test
    fun mapsAndSortsPointSetsClosestFirstWithClampedLast() {
        val mapped = mapRadar6Points(
            points = linkedMapOf(
                "b2b2b2b2b2b2b2b2" to point(distanceM = 55.0),
                "a1a1a1a1a1a1a1a1" to point(distanceM = 10.0),
                "c3c3c3c3c3c3c3c3" to point(distanceM = 25.0, clamped = true),
            ),
            names = mapOf("a1a1a1a1a1a1a1a1" to "Ana", "b2b2b2b2b2b2b2b2" to "Bob"),
            fallbackRangeM = 100,
        )
        assertEquals(3, mapped.size)
        assertEquals(listOf("a1a1a1a1a1a1a1a1", "b2b2b2b2b2b2b2b2", "c3c3c3c3c3c3c3c3"), mapped.map { it.peerIdHex })
        assertEquals(listOf("Ana", "Bob", ""), mapped.map { it.name })
        assertTrue("clamped points render last", mapped.last().clamped)
    }

    @Test
    fun mapsListEntriesByName() {
        val mapped = mapRadar6List(
            entries = linkedMapOf(
                "b2b2b2b2b2b2b2b2" to Radar6Plot.ListEntry(null, "Nearby, no direction"),
                "a1a1a1a1a1a1a1a1" to Radar6Plot.ListEntry(12.0, "Nearby, no direction (~12 m)"),
            ),
            names = mapOf("a1a1a1a1a1a1a1a1" to "Ana", "b2b2b2b2b2b2b2b2" to "Bob"),
        )
        assertEquals(listOf("Ana", "Bob"), mapped.map { it.name })
        assertEquals(12.0, mapped.first().rssiDistanceM!!, 0.0)
        assertNull(mapped.last().rssiDistanceM)
    }

    @Test
    fun emptyMapsStayEmpty() {
        assertTrue(mapRadar6Points(emptyMap()).isEmpty())
        assertTrue(mapRadar6List(emptyMap()).isEmpty())
    }

    @Test
    fun canvasPointsRoundTripTheGeometry() {
        val data = Radar6RadarData(
            points = listOf(
                point(distanceM = 25.0, clamped = true, rangeM = 25).toRadar6Point("a1a1a1a1a1a1a1a1", "Ana"),
            ),
            nearbyNoDirection = listOf(Radar6ListEntry("b2b2b2b2b2b2b2b2", "Bob", 12.0, "Nearby, no direction (~12 m)")),
            rangeM = 25,
        )
        val canvas = data.canvasPoints()
        assertEquals(setOf("a1a1a1a1a1a1a1a1"), canvas.keys)
        val rendered = canvas.getValue("a1a1a1a1a1a1a1a1")
        assertEquals(45.0, rendered.bearingDeg, 0.0)
        assertEquals(25.0, rendered.distanceM, 0.0)
        assertEquals("60 m", rendered.label)
        assertTrue(rendered.clamped)
        assertEquals(25, rendered.rangeM)
        // The canvas only reads geometry; the placeholders must never claim direction samples.
        assertEquals(0, rendered.own.samples)
    }
}
