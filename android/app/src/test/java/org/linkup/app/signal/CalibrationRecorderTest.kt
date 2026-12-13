package org.linkup.app.signal

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.io.path.createTempDirectory

/**
 * CAL-4 recorder tests (task 67fd8ba6): parity with `ios/LinkUpTests/CalibrationRecorderTests.swift`
 * and with what `tools/calibrate.py` parses.
 */
class CalibrationRecorderTest {

    private val t0 = 1_797_064_800.0 // bucket-aligned wall-clock seconds

    private fun recorder(closeRingDbm: Int = CalibrationRecorder.CLOSE_RING_DBM) =
        CalibrationRecorder(closeRingDbm = closeRingDbm)

    // ----------------------------------------------------------------------------------------
    // p75: nearest rank, identical to CalibrationRecorder.p75 (iOS) and tools/calibrate.py

    @Test
    fun p75UsesNearestRank() {
        assertNull(CalibrationRecorder.p75(emptyList()))
        assertEquals(-60, CalibrationRecorder.p75(listOf(-60)))
        // n = 4 -> rank ceil(3.0) = 3 -> index 2
        assertEquals(-60, CalibrationRecorder.p75(listOf(-80, -70, -60, -50)))
        // n = 5 -> rank ceil(3.75) = 4 -> index 3
        assertEquals(-60, CalibrationRecorder.p75(listOf(-90, -80, -70, -60, -50)))
        // order does not matter
        assertEquals(-50, CalibrationRecorder.p75(listOf(-50, -90, -70)))
        // n = 8 -> rank 6 -> index 5
        assertEquals(-55, CalibrationRecorder.p75(listOf(-90, -80, -75, -70, -65, -55, -50, -40)))
    }

    @Test
    fun p75MatchesPythonReferenceOnAWideVector() {
        // Vector mirrored in tools/calibrate.py's own doctest expectations (nearest rank, no interpolation).
        val samples = intArrayOf(-91, -84, -77, -71, -68, -66, -64, -63, -61, -59, -57)
        val ordered = samples.sorted()
        val expected = ordered[maxOf(0, kotlin.math.ceil(0.75 * ordered.size).toInt() - 1)]
        assertEquals(expected, CalibrationRecorder.p75(samples.toList()))
        assertEquals(-61, expected)
    }

    // ----------------------------------------------------------------------------------------
    // Rejected windows: bad RSSI and observations for a bucket that is not open

    @Test
    fun rejectedSamplesNeverEnterABucket() {
        val rec = recorder()
        assertNull(rec.rollIfNeeded(t0))

        rec.observeAmbient("aa", 0, t0 + 1.0) // 0 dBm is not a measurement
        rec.observeAmbient("aa", -128, t0 + 1.0) // below the supported window
        rec.observeAmbient("aa", 127, t0 + 1.0) // the scan-API "unknown RSSI" sentinel
        rec.observePeer("b2b2b2b2b2b2b2b2", 5, t0 + 1.0)
        // a bucket that was already closed by an earlier roll: the sample must be dropped, not
        // counted in the new bucket
        rec.observeAmbient("bb", -60, t0 - 30.0)

        val finished = rec.rollIfNeeded(t0 + 15.0)!!
        assertEquals(0, finished.bucketDevices)
        assertEquals(0, finished.droppedDevices)
        assertTrue(finished.peers.isEmpty())
        assertEquals(0, finished.closeRingN)
    }

    @Test
    fun observedSampleInsideTheOpenBucketIsCounted() {
        val rec = recorder()
        rec.rollIfNeeded(t0)
        rec.observeAmbient("aa", -60, t0 + 2.0)
        rec.observeAmbient("aa", -64, t0 + 3.0)
        rec.observePeer("b2b2b2b2b2b2b2b2", -55, t0 + 4.0)
        val finished = rec.rollIfNeeded(t0 + 15.0)!!
        assertEquals(1, finished.bucketDevices)
        assertEquals("p75 = -62 dBm is inside the -70 dBm close ring", 1, finished.closeRingN)
        assertEquals(1, finished.peers.size)
        assertEquals("b2b2b2b2b2b2b2b2", finished.peers[0].id)
        assertEquals(-55, finished.peers[0].rssiP75)
        assertEquals(1, finished.peers[0].n)
        assertEquals(t0.toLong(), finished.startSec.toLong())
        assertEquals((t0 + 15).toLong(), finished.endSec.toLong())
    }

    // ----------------------------------------------------------------------------------------
    // Close ring: union over the 2-minute window (8 x 15 s), then it ages out

    @Test
    fun closeRingIsTheUnionOfTheLastEightBuckets() {
        val rec = recorder()
        rec.rollIfNeeded(t0)

        // bucket 0: "aa" is close (p75 >= -70), "bb" is far
        rec.observeAmbient("aa", -60, t0 + 1.0)
        rec.observeAmbient("bb", -88, t0 + 1.0)
        assertEquals(1, rec.rollIfNeeded(t0 + 15.0)!!.closeRingN)

        // buckets 1..7: nothing else heard, "aa" must stay in the union for all 8 buckets
        for (i in 1..7) {
            val finished = rec.rollIfNeeded(t0 + (15 * (i + 1)))!!
            assertEquals("bucket $i still includes bucket 0 in the 2-minute union", 1, finished.closeRingN)
        }

        // bucket 8: bucket 0 has fallen out of the 8 x 15 s window
        val agedOut = rec.rollIfNeeded(t0 + (15 * 9))!!
        assertEquals(0, agedOut.closeRingN)
    }

    @Test
    fun closeRingThresholdIsInclusiveAndConfigurable() {
        val rec = recorder(closeRingDbm = -80)
        rec.rollIfNeeded(t0)
        rec.observeAmbient("aa", -80, t0 + 1.0) // exactly on the threshold = close
        rec.observeAmbient("cc", -81, t0 + 1.0)
        assertEquals(1, rec.rollIfNeeded(t0 + 15.0)!!.closeRingN)
    }

    // ----------------------------------------------------------------------------------------
    // Per-bucket caps

    @Test
    fun perDeviceAndPerBucketCapsAreEnforced() {
        val rec = recorder()
        rec.rollIfNeeded(t0)

        // 16 samples max per device, most recent kept
        val peerId = "b2b2b2b2b2b2b2b2"
        for (i in 0 until (CalibrationRecorder.MAX_SAMPLES_PER_DEVICE + 4)) {
            rec.observePeer(peerId, -60 - i, t0 + 1.0 + i * 0.01)
        }
        for (i in 0 until (CalibrationRecorder.MAX_DEVICES_PER_BUCKET + 3)) {
            rec.observeAmbient("dev$i", -60, t0 + 1.0)
        }

        val finished = rec.rollIfNeeded(t0 + 15.0)!!
        assertEquals(CalibrationRecorder.MAX_SAMPLES_PER_DEVICE, finished.peers.single().n)
        assertEquals(CalibrationRecorder.MAX_DEVICES_PER_BUCKET, finished.bucketDevices)
        assertEquals(3, finished.droppedDevices)
    }

    @Test
    fun resetDropsTheOpenBucket() {
        val rec = recorder()
        rec.rollIfNeeded(t0)
        rec.observeAmbient("aa", -60, t0 + 1.0)
        rec.reset()
        assertNull(rec.rollIfNeeded(t0 + 15.0))
        assertEquals(0, rec.rollIfNeeded(t0 + 40.0)!!.bucketDevices)
    }

    // ----------------------------------------------------------------------------------------
    // JSONL byte shape: the contract with tools/calibrate.py

    private fun goldenLine(): String {
        val stream = javaClass.classLoader!!.getResourceAsStream("cal4/golden_window_line.jsonl")
            ?: error("golden file cal4/golden_window_line.jsonl is missing from the test resources")
        return stream.use { it.readBytes().toString(Charsets.UTF_8) }.trim()
    }

    private fun sampleRecord() = CalibrationWindowRecord(
        dev = "a1a1a1a1a1a1a1a1",
        model = "sdk_gphone64_x86_64",
        bucketStartMs = 1_797_064_800_000L,
        tsMs = 1_797_064_815_000L,
        nWindow = 123.45,
        closeRingN = 7,
        closeRingDbm = -70,
        fgSec = 118.0,
        bucketDevices = 40,
        droppedDevices = 0,
        peers = listOf(CalibrationPeerRecord(id = "b2b2b2b2b2b2b2b2", rssiP75 = -61, n = 9)),
    )

    @Test
    fun jsonlLineIsByteIdenticalToTheGoldenFile() {
        assertEquals(goldenLine(), sampleRecord().toJsonLine())
    }

    @Test
    fun jsonlLineCarriesExactlyTheKeysCalibratePyRequires() {
        // tools/calibrate.py REQUIRED_KEYS plus the peer keys it reads; anything else is drift.
        val required = setOf(
            "v", "kind", "os", "model", "dev", "bucket_start_ms", "ts_ms", "n_window",
            "close_ring_n", "close_ring_dbm", "fg_sec", "bucket_devices", "dropped_devices", "peers",
        )
        val line = sampleRecord().toJsonLine()
        // Order-independent: collapse the peers array, then compare the key set only.
        val flat = line.replace(Regex("\"peers\":\\[.*\\]"), "\"peers\":[]")
        val keys = Regex("\"([a-z_0-9]+)\":").findAll(flat).map { it.groupValues[1] }.toSet()
        assertEquals(required, keys)
        // The peer object is pinned byte-for-byte: exactly id / n / rssi_p75, in the iOS sorted-key order.
        val peerStart = line.indexOf("\"peers\":[") + "\"peers\":[".length
        val peerEnd = line.indexOf("}]", peerStart)
        assertTrue("the peers array must end with }]", peerEnd > peerStart)
        val peerJson = line.substring(peerStart, peerEnd + 1)
        assertEquals("{\"id\":\"b2b2b2b2b2b2b2b2\",\"n\":9,\"rssi_p75\":-61}", peerJson)
        assertEquals("android", sampleRecord().os)
        assertEquals("cal_window", sampleRecord().kind)
        assertEquals(1, sampleRecord().v)
    }

    @Test
    fun numbersArePlainDecimalsAndStringsAreEscaped() {
        val rec = sampleRecord().copy(model = "SM-A366B \"quoted\"\\model", nWindow = 3.0, fgSec = 120.0)
        val line = rec.toJsonLine()
        assertTrue(line.contains("\"n_window\":3.0"))
        assertTrue(line.contains("\"fg_sec\":120.0"))
        assertFalse("no scientific notation may ever reach the fitter", line.contains("E-"))
        assertTrue(line.contains("\"model\":\"SM-A366B \\\"quoted\\\"\\\\model\""))
    }

    // ----------------------------------------------------------------------------------------
    // Append-only 5 MB store (iOS parity: stop, never trim)

    @Test
    fun logStoreAppendsAndStopsAtTheCap() {
        val dir = createTempDirectory("cal4_store").toFile()
        try {
            val store = CalibrationLogStore(File(dir, CalibrationLogStore.FILE_NAME), maxBytes = 1024L)
            assertTrue(store.append(sampleRecord()))
            assertEquals(1, store.lineCount())
            val lineBytes = store.sizeBytes()
            assertTrue(lineBytes > 0L)

            // Keep appending: whole lines are accepted until the next one would cross the cap, then the
            // store refuses. Unlike the LOG-v1 ring store it never trims, so calibrate.py sees a
            // gap-free run of complete records.
            var accepted = 1
            while (store.append(sampleRecord())) accepted += 1
            assertTrue("more than one line must fit in 1 KiB", accepted > 1)
            assertTrue("the file never crosses maxBytes", store.sizeBytes() <= 1024L)
            assertEquals("whole lines only", (1024L / lineBytes).toInt(), accepted)
            assertEquals(lineBytes * accepted, store.sizeBytes())
            assertEquals(accepted, store.lineCount())

            store.clear()
            assertEquals(0, store.lineCount())
            assertEquals(0L, store.sizeBytes())
        } finally {
            dir.deleteRecursively()
        }
    }
}
