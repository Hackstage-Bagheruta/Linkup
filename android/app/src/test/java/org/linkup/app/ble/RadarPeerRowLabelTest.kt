package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * N1 (RADAR-PRECISION 5151407c): the radar peer row must not print a sub-5 m number that RSSI
 * cannot support ("Very close · About 1 m"); every other band keeps the CAL-2 wording.
 */
class RadarPeerRowLabelTest {
    @Test
    fun subFiveMetresBecomesCloseBy() {
        assertEquals("Close by", radarPeerRowLabel("Very close \u00B7 About 1 m", 1.4))
        assertEquals("Close by", radarPeerRowLabel("Very close", 0.0))
        assertEquals("Close by", radarPeerRowLabel("Very close \u00B7 About 4 m", 4.99))
    }

    @Test
    fun fiveMetresKeepsTheExistingWording() {
        assertEquals("Very close \u00B7 About 5 m", radarPeerRowLabel("Very close \u00B7 About 5 m", 5.0))
        assertEquals("Nearby", radarPeerRowLabel("Nearby", 12.0))
    }

    @Test
    fun unknownDistanceKeepsTheExistingWording() {
        assertEquals("Very close \u00B7 About 1 m", radarPeerRowLabel("Very close \u00B7 About 1 m", null))
        assertEquals("Nearby", radarPeerRowLabel("Nearby", Double.NaN))
    }
}
