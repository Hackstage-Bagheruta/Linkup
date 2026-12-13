package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6Plot

/**
 * Android Radar6 app-side (8d6f4fed): the presentation rules the canvas now obeys.
 *
 * LOC-FUSE §9 F2: "`bearingKnown: false` → the radar draws the friend on the centre 'direction
 * unknown' marker with the label". LOC-FUSE §9 F3: "`close by` carries no number ... `\"Close by, no
 * direction\"` in the list (`r6ListLabel`)".
 *
 * The first test fails on the old canvas, which drew every point at its GPS bearing regardless.
 */
class Radar6CanvasLayoutTest {

    private fun point(
        bearingDeg: Double = 90.0,
        bearingKnown: Boolean = true,
        distanceM: Double = 60.0,
        haloM: Double = 7.0,
        label: String = "60 m",
        labelKind: String = "exact",
    ): Radar6Plot.Point = Radar6Plot.Point(
        bearingDeg = bearingDeg,
        bearingKnown = bearingKnown,
        distanceM = distanceM,
        trueDistanceM = distanceM,
        haloM = haloM,
        label = label,
        labelKind = labelKind,
        clamped = false,
        rangeM = 100,
        own = Radar6.SmoothedFix(lat = 0.0, lon = 0.0, accuracyM = 5.0, samples = 1, reset = false),
        peer = Radar6.SmoothedFix(lat = 0.0, lon = 0.0, accuracyM = 5.0, samples = 1, reset = false),
    )

    @Test
    fun noBearingMarkerWhenTheDirectionIsUnknown() {
        val placement = Radar6CanvasLayout.placement(
            point(bearingDeg = 90.0, bearingKnown = false, distanceM = 60.0, label = "close by", labelKind = "close"),
            name = "Ania",
            headingDeg = 0.0,
            headingUp = true,
            rangeM = 100,
        )
        assertTrue("F2: must collapse to the centre marker", placement.directionUnknown)
        assertNull("F2: no angle may be drawn, so no arrow/dot at a bearing", placement.relDeg)
        assertEquals(0.0, placement.radiusFraction, 0.0)
        assertEquals("Ania \u00B7 close by \u00B7 direction unknown", placement.label)
        assertFalse("the label must not print a number for close by (F3)", placement.label.contains("("))
    }

    @Test
    fun bearingIsPlacedWhenItIsKnown() {
        val placement = Radar6CanvasLayout.placement(
            point(bearingDeg = 90.0, distanceM = 50.0),
            name = "Ania",
            headingDeg = 0.0,
            headingUp = true,
            rangeM = 100,
        )
        assertFalse(placement.directionUnknown)
        assertNotNull("a known bearing must produce an angle", placement.relDeg)
        assertEquals(90.0, placement.relDeg!!, 1e-9)
        assertEquals(0.5, placement.radiusFraction, 1e-9)
        assertEquals("Ania \u00B7 60 m", placement.label)
    }

    @Test
    fun northUpIgnoresTheHeading() {
        val placement = Radar6CanvasLayout.placement(
            point(bearingDeg = 90.0),
            name = null,
            headingDeg = 45.0,
            headingUp = false,
            rangeM = 100,
        )
        assertEquals("north-up draws the absolute bearing", 90.0, placement.relDeg!!, 1e-9)
        assertEquals("60 m", placement.label)
    }

    @Test
    fun listWordingFollowsF3Everywhere() {
        // Rows come from the model's ListEntry (r6ListLabel), never from a second literal.
        assertEquals("Close by, no direction", Radar6CanvasLayout.listRowLabel(Radar6Plot.ListEntry(4.9, Radar6.r6ListLabel(4.9))))
        assertEquals(
            "Nearby, no direction (~7 m)",
            Radar6CanvasLayout.listRowLabel(Radar6Plot.ListEntry(7.0, Radar6.r6ListLabel(7.0))),
        )
        assertEquals("Nearby, no direction", Radar6CanvasLayout.listRowLabel(Radar6Plot.ListEntry(null, Radar6.r6ListLabel(null))))
        // The header/footer wording is the same function the rows use.
        assertEquals("Nearby, no direction", Radar6CanvasLayout.listHeader())
        assertEquals(Radar6.r6ListLabel(null), Radar6CanvasLayout.listHeader())
        // F3: under 5 m the RSSI distance is never a number.
        assertFalse(Radar6.r6ListLabel(4.9).contains("("))
        assertTrue(Radar6.r6ListLabel(5.0).contains("5 m"))
    }
}
