package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** HEAT-GRID v2 GET /grid: body parsing + signed-frame verification before any cell is trusted. */
class HeatGridSyncTest {
    private val seed = ByteArray(32) { (it + 1).toByte() }
    private val publicKey = Ed25519Crypto.publicKeyFromSeed(seed)
    private val srcId = Ed25519Crypto.orgSrcId(publicKey)
    private val snapshotAt = 1_797_126_000L

    private fun store() = OrgKeyStore(listOf(OrganizerKey(1, publicKey, "test")))

    private fun signedFrame(
        cells: List<HeatGrid.PayloadCell> = listOf(HeatGrid.PayloadCell(239070057917L, 3, 2)),
        createdAt: Long = snapshotAt,
        keyId: Int = 1,
        tamperSignature: Boolean = false,
    ): ByteArray {
        val payload = HeatGrid.encodeGridPayload(cells, keyId = keyId, snapshotAt = createdAt)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x44 }),
            createdAt = createdAt,
            ttlSec = 300,
            srcId = srcId,
            dstId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0xFF.toByte() }),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned))
        if (tamperSignature) sig[0] = (sig[0].toInt() xor 0x01).toByte()
        return FrameCodec.encode(unsigned.copy(signature = sig))
    }

    @Test
    fun parsesTheSpecResponseShape() {
        val body = """
            {"version":2,"snapshot_at":1797126000,"ttl_sec":300,"reemit_sec":90,
             "cell_count":1,"frame_hex":"0106026b1df7700137a9af95bd32",
             "frame_b64":"AQYCax33cAE3qa+VvTI="}
        """.trimIndent()
        val parsed = HeatGridSync.parseResponse(body)
        assertNotNull(parsed)
        assertEquals(2, parsed!!.version)
        assertEquals(snapshotAt, parsed.snapshotAt)
        assertEquals(300L, parsed.ttlSec)
        assertEquals(90L, parsed.reemitSec)
        assertEquals(1, parsed.cellCount)
        assertEquals("0106026b1df7700137a9af95bd32", parsed.frameHex)
    }

    @Test
    fun rejectsAnythingThatIsNotAUsableV2Response() {
        assertNull("v1 body", HeatGridSync.parseResponse("""{"version":1,"cell_count":1}"""))
        assertNull("no frame", HeatGridSync.parseResponse("""{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1}"""))
        assertNull("odd hex", HeatGridSync.parseResponse("""{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1,"frame_hex":"abc"}"""))
        assertNull("non-hex", HeatGridSync.parseResponse("""{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1,"frame_hex":"zz"}"""))
        assertNull("zero cells", HeatGridSync.parseResponse("""{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":0,"frame_hex":"00"}"""))
        assertNull("not json", HeatGridSync.parseResponse("<html>404</html>"))
    }

    @Test
    fun verifiesTheSignedFrameBeforeTrustingCells() {
        val snapshot = HeatGridSync.decodeFrame(signedFrame(), store(), nowSec = snapshotAt + 10)
        assertNotNull(snapshot)
        assertEquals(snapshotAt, snapshot!!.timestamp)
        assertEquals(1, snapshot.cells.size)
        assertEquals(239070057917L, snapshot.cells[0].cellId)
        assertEquals(3, snapshot.cells[0].level)
        assertEquals(2, snapshot.cells[0].reporterBucket)

        assertNull("bad signature", HeatGridSync.decodeFrame(signedFrame(tamperSignature = true), store(), snapshotAt + 10))
        assertNull("unknown key", HeatGridSync.decodeFrame(signedFrame(), OrgKeyStore(), snapshotAt + 10))
        assertNull("expired", HeatGridSync.decodeFrame(signedFrame(), store(), nowSec = snapshotAt + 301))

        // The response body cannot claim a snapshot the signed frame does not carry.
        val honest = GridResponse(2, snapshotAt, 300, 90, 1, signedFrame().toLowerHex())
        assertNotNull(HeatGridSync.decodeResponse(honest, store(), snapshotAt + 10))
        assertNull(HeatGridSync.decodeResponse(honest.copy(snapshotAt = snapshotAt + 1), store(), snapshotAt + 10))
        assertNull(HeatGridSync.decodeResponse(honest.copy(cellCount = 2), store(), snapshotAt + 10))
        assertNull(HeatGridSync.decodeResponse(honest.copy(frameHex = "zz"), store(), snapshotAt + 10))
    }

    @Test
    fun aV1FrameCannotBeReinterpretedAsAGrid() {
        // v1 payload: key 1, kind 6, version 1, timestamp, 32 zones (16 packed bytes). A v2 reader must not
        // reinterpret it; the version byte is what keeps the two layouts apart.
        val v1Payload = ByteArray(8 + 16)
        v1Payload[0] = 1
        v1Payload[1] = HeatGrid.KIND_HEATMAP.toByte()
        v1Payload[2] = 1
        v1Payload[3] = ((snapshotAt ushr 24) and 0xff).toByte()
        v1Payload[4] = ((snapshotAt ushr 16) and 0xff).toByte()
        v1Payload[5] = ((snapshotAt ushr 8) and 0xff).toByte()
        v1Payload[6] = (snapshotAt and 0xff).toByte()
        v1Payload[7] = 32
        assertNull(HeatGridSync.decodeFrame(signedRawFor(v1Payload), store(), snapshotAt + 10))
    }

    @Test
    fun frameCodecAcceptsBothPayloadVersions() {
        // v2 (grid) and v1 (32 zones) coexist on the same BCAST kind; the version byte separates them.
        assertTrue("v2 accepted", FrameCodec.decode(signedFrame()) is FrameDecodeResult.Ok)
        val v1Payload = ByteArray(8 + 16)
        v1Payload[0] = 1
        v1Payload[1] = HeatGrid.KIND_HEATMAP.toByte()
        v1Payload[2] = 1
        v1Payload[3] = ((snapshotAt ushr 24) and 0xff).toByte()
        v1Payload[4] = ((snapshotAt ushr 16) and 0xff).toByte()
        v1Payload[5] = ((snapshotAt ushr 8) and 0xff).toByte()
        v1Payload[6] = (snapshotAt and 0xff).toByte()
        v1Payload[7] = 32
        assertTrue("v1 still accepted", FrameCodec.decode(signedRawFor(v1Payload)) is FrameDecodeResult.Ok)
    }

    @Test
    fun coordinatorFetchesAtMostOncePerNinetySecondsAndNeverWithoutACell() {
        var gridCalls = 0
        val frame = signedFrame()
        val fake = object : HeatmapSyncService {
            override fun postCrowd(uplink: CrowdUplink, nowSec: Long): Boolean = false
            override fun fetchHeatmap(): ByteArray? = null
            override fun fetchGrid(cellId: Long): ByteArray? {
                gridCalls += 1
                return frame
            }
        }
        val coordinator = HeatmapSyncCoordinator(fake)
        var accepted = 0
        coordinator.runGrid(1_000, null) { accepted += 1 }
        assertEquals("no own cell -> no request", 0, gridCalls)
        coordinator.runGrid(1_000, 160000400000L) { accepted += 1 }
        assertEquals(1, gridCalls)
        assertEquals(1, accepted)
        coordinator.runGrid(1_089, 160000400000L) { accepted += 1 }
        assertEquals("within 90 s", 1, gridCalls)
        coordinator.runGrid(1_090, 160000400000L) { accepted += 1 }
        assertEquals("at 90 s", 2, gridCalls)
    }

    private fun signedRawFor(payload: ByteArray): ByteArray {
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x55 }),
            createdAt = snapshotAt,
            ttlSec = 300,
            srcId = srcId,
            dstId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0xFF.toByte() }),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned))
        return FrameCodec.encode(unsigned.copy(signature = sig))
    }
}
