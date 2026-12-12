package org.linkup.app.signal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ui.ReleaseWording
import java.io.File
import java.util.UUID

/**
 * CAL-3 (20b681fb) parity tests: close-ring levels, adjacent-epoch hysteresis,
 * organizer fusion, offline nibiru.geojson stage geofence, polygon holes,
 * iBeacon/Eddystone infrastructure beacon filter, and 2,000 adverts/s batching.
 */
class Cal3CrowdLevelsTest {

    private fun loadNibiruGeoJson(): String {
        val candidates = listOf(
            File("../fixtures/map/nibiru.geojson"),
            File("../../fixtures/map/nibiru.geojson"),
            File("fixtures/map/nibiru.geojson"),
        )
        val file = candidates.firstOrNull { it.exists() }
            ?: error("Could not locate fixtures/map/nibiru.geojson from ${File(".").absolutePath}")
        return file.readText(Charsets.UTF_8)
    }

    @Test
    fun levelThresholdsMatchResearchPriors() {
        val cases = listOf(
            0 to 0,
            23 to 0,
            24 to 1,
            59 to 1,
            60 to 2,
            89 to 2,
            90 to 3,
            119 to 3,
            120 to 4,
            500 to 4,
        )
        for ((count, expected) in cases) {
            assertEquals("count=$count", expected, CrowdLevelModel.level(count))
        }
        assertEquals("Packed", ReleaseWording.crowdLevelWord(CrowdLevelModel.level(120)))
    }

    @Test
    fun closeRingUsesMinus70AfterOffsetAndSkips127() {
        assertTrue(CrowdLevelModel.isInCloseRing(-70))
        assertTrue(CrowdLevelModel.isInCloseRing(-45))
        assertFalse(CrowdLevelModel.isInCloseRing(-71))
        assertFalse(CrowdLevelModel.isInCloseRing(127))

        val shifted = CrowdLevelConstants.CAL3.copy(androidRssiOffsetDb = 3)
        assertTrue(CrowdLevelModel.isInCloseRing(-73, shifted))
        assertFalse(CrowdLevelModel.isInCloseRing(-74, shifted))
    }

    @Test
    fun hysteresisRequiresTwoAdjacentWindowsAndClearsOnGapOrNull() {
        val h = CrowdLevelHysteresis()
        assertEquals(1, h.update(rawLevel = 1, epoch = 10L))
        assertEquals(1, h.update(rawLevel = 3, epoch = 11L))
        assertEquals(1, h.update(rawLevel = 3, epoch = 11L)) // same window counts once
        assertEquals(3, h.update(rawLevel = 3, epoch = 12L)) // 2nd adjacent window switches
        assertEquals(3, h.update(rawLevel = 2, epoch = 13L))
        assertEquals(3, h.update(rawLevel = 4, epoch = 14L)) // candidate changed -> restart
        assertEquals(4, h.update(rawLevel = 4, epoch = 15L))

        // Gap in epochs restarts the streak (matching iOS dfd73f2)
        assertEquals(4, h.update(rawLevel = 2, epoch = 21L))
        assertEquals(4, h.update(rawLevel = 2, epoch = 23L)) // skipped 22 -> streak resets to 1
        assertEquals(2, h.update(rawLevel = 2, epoch = 24L)) // 23 -> 24 adjacent -> switches

        // Return to shown resets candidate
        assertEquals(2, h.update(rawLevel = 4, epoch = 30L))
        assertEquals(2, h.update(rawLevel = 2, epoch = 31L))
        assertEquals(2, h.update(rawLevel = 4, epoch = 32L))

        // Insufficient data clears immediately
        assertNull(h.update(rawLevel = null, epoch = 33L))
        assertNull(h.shown)
    }

    @Test
    fun organizerFusionFreshWinsThenFallsBackToLocal() {
        val now = 1_797_064_800L
        assertEquals(
            FusedCrowdLevel(1, FusedCrowdLevel.Source.ORGANIZER),
            FusedCrowdLevel.fuse(
                organizerLevel = 1,
                organizerUpdatedAtSec = now - 14L * 60L,
                localLevel = 4,
                nowSec = now,
            ),
        )
        assertEquals(
            FusedCrowdLevel(4, FusedCrowdLevel.Source.LOCAL),
            FusedCrowdLevel.fuse(
                organizerLevel = 1,
                organizerUpdatedAtSec = now - 16L * 60L,
                localLevel = 4,
                nowSec = now,
            ),
        )
        assertNull(
            FusedCrowdLevel.fuse(
                organizerLevel = 1,
                organizerUpdatedAtSec = now - 3600L,
                localLevel = null,
                nowSec = now,
            ),
        )
        assertEquals(
            4,
            FusedCrowdLevel.fuse(
                organizerLevel = 9,
                organizerUpdatedAtSec = now,
                localLevel = null,
                nowSec = now,
            )?.level,
        )
    }

    @Test
    fun geofenceMatchesNibiruStagePolygons() {
        val fence = StageGeofence.fromGeoJson(loadNibiruGeoJson())
        assertTrue(fence.stageCount >= 2)
        assertEquals("Main Stage", fence.stageName(lat = 43.96585, lon = 28.64305))
        assertEquals("Garden Stage", fence.stageName(lat = 43.96300, lon = 28.64520))
        assertNull(fence.stageName(lat = 43.9640, lon = 28.6440)) // between stages -> near you
        assertNull(fence.stageName(lat = 44.4268, lon = 26.1025)) // Bucharest -> outside
    }

    @Test
    fun polygonHoleIsOutside() {
        val outer = listOf(
            doubleArrayOf(0.0, 0.0),
            doubleArrayOf(10.0, 0.0),
            doubleArrayOf(10.0, 10.0),
            doubleArrayOf(0.0, 10.0),
            doubleArrayOf(0.0, 0.0),
        )
        val hole = listOf(
            doubleArrayOf(4.0, 4.0),
            doubleArrayOf(6.0, 4.0),
            doubleArrayOf(6.0, 6.0),
            doubleArrayOf(4.0, 6.0),
            doubleArrayOf(4.0, 4.0),
        )
        assertTrue(StageGeofence.contains(listOf(outer, hole), lon = 2.0, lat = 2.0))
        assertFalse(StageGeofence.contains(listOf(outer, hole), lon = 5.0, lat = 5.0))
        assertFalse(StageGeofence.contains(listOf(outer), lon = 11.0, lat = 5.0))
    }

    @Test
    fun dropsIBeaconAndEddystoneKeepsOrdinaryPhones() {
        val iBeaconPayload = byteArrayOf(0x02, 0x15) + ByteArray(21) { 0xAB.toByte() }
        val iBeaconRaw = byteArrayOf(0x4C, 0x00) + iBeaconPayload
        assertTrue(AdvertClassifier.isIBeaconApplePayload(iBeaconPayload))
        assertTrue(AdvertClassifier.isIBeaconRaw(iBeaconRaw))
        assertTrue(AdvertClassifier.isInfrastructureBeacon(iBeaconPayload, emptyList(), emptyList()))
        assertTrue(
            AdvertClassifier.isInfrastructureBeacon(
                null,
                listOf(AdvertClassifier.EDDYSTONE_UUID),
                emptyList(),
            ),
        )
        assertTrue(
            AdvertClassifier.isInfrastructureBeacon(
                null,
                emptyList(),
                listOf(AdvertClassifier.EDDYSTONE_UUID),
            ),
        )

        // Ordinary Apple Continuity iPhone advert must NOT be filtered
        val appleContinuity = byteArrayOf(0x10, 0x05, 0x01)
        assertFalse(AdvertClassifier.isInfrastructureBeacon(appleContinuity, emptyList(), emptyList()))
        assertFalse(
            AdvertClassifier.isInfrastructureBeacon(
                null,
                listOf(UUID.fromString("6E400001-B5A3-F393-E0A9-E50E24DCCA9E")),
                emptyList(),
            ),
        )
        assertFalse(AdvertClassifier.isInfrastructureBeacon(null, emptyList(), emptyList()))
    }

    @Test
    fun batcherKeepsStrongestRssiPerDeviceAndHandles2000AdvertsPerSec() {
        val batcher = PassiveAdvertBatcher()
        batcher.record("A", -80, 1L)
        batcher.record("A", -60, 2L)
        batcher.record("A", 127, 3L)
        batcher.record("B", -90, 2L)
        val first = batcher.drain().sortedBy { it.deviceId }
        assertEquals(
            listOf(
                PassiveAdvertBatcher.Advert("A", -60, 3L),
                PassiveAdvertBatcher.Advert("B", -90, 2L),
            ),
            first,
        )
        assertTrue(batcher.drain().isEmpty())

        // 2,000 adverts/s for 2 s (4,000 records across 1,500 unique devices)
        val ids = (0 until 1500).map { "device-$it" }
        val t0 = System.nanoTime()
        for (i in 0 until 4000) {
            batcher.record(ids[i % ids.size], -50 - (i % 40), 1_797_064_800L + (i / 2000L))
        }
        val recordMs = (System.nanoTime() - t0) / 1_000_000.0
        val t1 = System.nanoTime()
        val batch = batcher.drain()
        val allRing = WindowedHll()
        val closeRing = WindowedHll()
        for (a in batch) {
            allRing.add(a.deviceId, a.seenAtSec)
            if (CrowdLevelModel.isInCloseRing(a.rssi)) {
                closeRing.add(a.deviceId, a.seenAtSec)
            }
        }
        val drainMs = (System.nanoTime() - t1) / 1_000_000.0

        assertEquals(1500, batch.size)
        assertTrue("4000 records took ${recordMs}ms", recordMs < 500.0)
        assertTrue("drain + HLL took ${drainMs}ms", drainMs < 500.0)
        assertTrue(closeRing.estimate(1_797_064_802L) > 500.0)
    }
}
