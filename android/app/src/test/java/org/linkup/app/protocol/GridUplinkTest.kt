package org.linkup.app.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** HEAT-GRID v2 `POST /grid`: 63-byte domain-separated preimage, crowd-key signature, 60 s cadence. */
class GridUplinkTest {
    private val reportSeed = ByteArray(32) { (it + 7).toByte() }
    private val crowdSeed = CrowdKey.deriveCrowdSeed(reportSeed)
    private val cell = 239070057917L

    @Test
    fun signedBytesMatchTheV2Preimage() {
        val pk = Ed25519Crypto.publicKeyFromSeed(crowdSeed)
        val bytes = HeatGridUplink.signedBytes(cell, 3, 2, 1_797_126_000L, pk)
        assertEquals(63, bytes.size)
        assertEquals(HeatGridUplink.DOMAIN, String(bytes.copyOfRange(0, 17), Charsets.US_ASCII))
        // cell_id is the u64 BE of the same 39-bit id
        var id = 0L
        for (i in 17 until 25) id = (id shl 8) or (bytes[i].toLong() and 0xff)
        assertEquals(cell, id)
        assertEquals(3, bytes[25].toInt())
        assertEquals(2, bytes[26].toInt())
        assertArrayEquals(pk, bytes.copyOfRange(31, 63))
    }

    @Test
    fun signatureUsesTheCrowdKeyNotTheReportKey() {
        val uplink = HeatGridUplink.sign(cell, 4, 1, 1_797_126_000L, crowdSeed)
        val preimage = HeatGridUplink.signedBytes(cell, 4, 1, 1_797_126_000L, uplink.publicKey)
        assertTrue(Ed25519Crypto.verify(uplink.publicKey, preimage, uplink.signature))
        assertNotEquals(
            Ed25519Crypto.publicKeyFromSeed(reportSeed).toLowerHex(),
            uplink.publicKey.toLowerHex(),
        )
        val tampered = preimage.copyOf().also { it[25] = 0 }
        assertFalse(Ed25519Crypto.verify(uplink.publicKey, tampered, uplink.signature))
    }

    @Test
    fun uploadGateMatchesCrowdV1() {
        assertTrue(HeatGridUplink.canUpload(true, 31.0, 5, 10.0, 20.0, null, 1_000))
        assertFalse("opt-in", HeatGridUplink.canUpload(false, 31.0, 5, 10.0, 20.0, null, 1_000))
        assertFalse("scan window", HeatGridUplink.canUpload(true, 29.9, 5, 10.0, 20.0, null, 1_000))
        assertFalse("density", HeatGridUplink.canUpload(true, 31.0, 4, 10.0, 20.0, null, 1_000))
        assertFalse("stale fix", HeatGridUplink.canUpload(true, 31.0, 5, 121.0, 20.0, null, 1_000))
        assertFalse("coarse fix", HeatGridUplink.canUpload(true, 31.0, 5, 10.0, 31.0, null, 1_000))
        assertFalse("60 s floor", HeatGridUplink.canUpload(true, 31.0, 5, 10.0, 20.0, 970L, 1_000))
        assertTrue("at 60 s", HeatGridUplink.canUpload(true, 31.0, 5, 10.0, 20.0, 940L, 1_000))
        // Preimage refuses values a server would reject, instead of sending a bad signature.
        assertFalse(runCatching {
            HeatGridUplink.signedBytes(1L shl 40, 1, 0, 1_000, ByteArray(32))
        }.isSuccess)
        assertFalse(runCatching {
            HeatGridUplink.signedBytes(cell, 5, 0, 1_000, ByteArray(32))
        }.isSuccess)
        assertFalse(runCatching {
            HeatGridUplink.signedBytes(cell, 1, 8, 1_000, ByteArray(32))
        }.isSuccess)
    }

    @Test
    fun coordinatorPostsAtMostOncePerSixtySeconds() {
        var posts = 0
        val fake = object : HeatmapSyncService {
            override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean = false
            override fun fetchHeatmap(): ByteArray? = null
            override fun postGrid(uplink: GridUplink): Boolean {
                posts += 1
                return true
            }
        }
        val coordinator = HeatmapSyncCoordinator(fake)
        val uplink = HeatGridUplink.sign(cell, 2, 0, 1_000, crowdSeed)
        coordinator.runGridUplink(1_000, true, uplink)
        assertEquals(1, posts)
        coordinator.runGridUplink(1_059, true, uplink)
        assertEquals("within 60 s", 1, posts)
        coordinator.runGridUplink(1_060, true, uplink)
        assertEquals("at 60 s", 2, posts)
        coordinator.runGridUplink(1_200, false, uplink)
        assertEquals("opt-in off", 2, posts)
        coordinator.runGridUplink(1_300, true, null)
        assertEquals("no uplink", 2, posts)
    }
}
