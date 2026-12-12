package org.linkup.app.ui.theme

import org.junit.Assert.assertEquals
import org.junit.Test

class CrowdScaleTest {

    @Test
    fun tokenHexValuesMatchDocsDesignTokens1c() {
        assertEquals(0xFF00FF00.toInt(), CrowdScale.GREEN)
        assertEquals(0xFFFFE14D.toInt(), CrowdScale.YELLOW)
        assertEquals(0xFFFF9F1C.toInt(), CrowdScale.ORANGE)
        assertEquals(0xFFFF3B30.toInt(), CrowdScale.RED)
    }

    @Test
    fun levelMapsToColourAndLabelWithClamping() {
        assertEquals(CrowdScale.GREEN, CrowdScale.colorForLevel(0))
        assertEquals(CrowdScale.GREEN, CrowdScale.colorForLevel(1))
        assertEquals(CrowdScale.YELLOW, CrowdScale.colorForLevel(2))
        assertEquals(CrowdScale.ORANGE, CrowdScale.colorForLevel(3))
        assertEquals(CrowdScale.RED, CrowdScale.colorForLevel(4))
        assertEquals(CrowdScale.GREEN, CrowdScale.colorForLevel(-3))
        assertEquals(CrowdScale.RED, CrowdScale.colorForLevel(9))

        assertEquals(listOf("Quiet", "Easy", "Busy", "Crowded", "Packed"), (0..4).map(CrowdScale::labelForLevel))
        assertEquals("Quiet", CrowdScale.labelForLevel(-1))
        assertEquals("Packed", CrowdScale.labelForLevel(7))
    }

    @Test
    fun queueMinutesMapToTrafficLight() {
        assertEquals(CrowdScale.GREEN, CrowdScale.colorForQueueMinutes(0))
        assertEquals(CrowdScale.GREEN, CrowdScale.colorForQueueMinutes(4))
        assertEquals(CrowdScale.YELLOW, CrowdScale.colorForQueueMinutes(5))
        assertEquals(CrowdScale.YELLOW, CrowdScale.colorForQueueMinutes(14))
        assertEquals(CrowdScale.ORANGE, CrowdScale.colorForQueueMinutes(15))
        assertEquals(CrowdScale.ORANGE, CrowdScale.colorForQueueMinutes(29))
        assertEquals(CrowdScale.RED, CrowdScale.colorForQueueMinutes(30))
    }
}
