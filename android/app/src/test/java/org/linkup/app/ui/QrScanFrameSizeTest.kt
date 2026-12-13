package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** QR-PAIR-FIX: the scanner decodes a frame large enough for a ~53-module pairing code at arm's length. */
class QrScanFrameSizeTest {
    @Test
    fun prefersTheSupportedSizeClosestTo720p() {
        val s24Like = listOf(4000 to 3000, 1920 to 1080, 1440 to 1080, 1280 to 720, 1024 to 768, 640 to 480, 320 to 240)
        assertEquals(1280 to 720, QrScanFrameSize.choose(s24Like))
    }

    @Test
    fun neverPicksAFrameLargerThan1080p() {
        assertEquals(1920 to 1080, QrScanFrameSize.choose(listOf(4000 to 3000, 3840 to 2160, 1920 to 1080)))
    }

    @Test
    fun picksTheNearestWhenThereIsNo720p() {
        assertEquals(1280 to 960, QrScanFrameSize.choose(listOf(1600 to 1200, 1280 to 960, 640 to 480)))
    }

    @Test
    fun fallsBackTo640x480WhenNothingUsableIsListed() {
        assertEquals(640 to 480, QrScanFrameSize.choose(emptyList()))
        assertEquals(640 to 480, QrScanFrameSize.choose(listOf(4000 to 3000)))
    }
}
