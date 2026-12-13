package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * PARITY-FIX-1 D6: a direct-only frame is delivered once and its msg_id enters the dedup set;
 * a frame the verifier rejects must NOT be remembered (so a later valid copy still delivers).
 */
class RelayEngineDirectTest {
    private val own = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x11.toByte() })
    private val peer = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x22.toByte() })

    private fun directFrame(nowSec: Long = 1_000L): LinkUpFrame = LinkUpFrame(
        type = FrameType.FRIEND_ACK,
        maxHops = 0,
        msgId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x33.toByte() }),
        createdAt = nowSec,
        ttlSec = BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC,
        srcId = peer,
        dstId = own,
        payload = ByteArray(BleSpec.FRIEND_ACK_PAYLOAD_LEN),
        signature = ByteArray(BleSpec.SIGNATURE_SIZE),
    )

    @Test
    fun replayedDirectFrameIsDeliveredOnceThenDeduped() {
        var deliveries = 0
        val engine = RelayEngine(
            ownUserId = own,
            orgKeyStore = OrgKeyStore(),
            clockSec = { 1_000L },
            listener = object : RelayEventListener {
                override fun onDirectControlFrameDelivered(frame: LinkUpFrame): DropReason? {
                    deliveries += 1
                    return null
                }
            },
        )
        val raw = FrameCodec.encode(directFrame())
        assertTrue(engine.onReceiveRaw(raw, 1_000L) is ReceiveOutcome.Deliver)
        val replay = engine.onReceiveRaw(raw, 1_000L)
        assertTrue("replay must be a duplicate drop", replay is ReceiveOutcome.Drop)
        assertEquals(DropReason.DUPLICATE, (replay as ReceiveOutcome.Drop).reason)
        assertEquals("verifier ran once", 1, deliveries)
    }

    @Test
    fun rejectedDirectFrameIsNotRememberedSoAValidRetryStillDelivers() {
        var accept = false
        val engine = RelayEngine(
            ownUserId = own,
            orgKeyStore = OrgKeyStore(),
            clockSec = { 1_000L },
            listener = object : RelayEventListener {
                override fun onDirectControlFrameDelivered(frame: LinkUpFrame): DropReason? =
                    if (accept) null else DropReason.BAD_SIGNATURE
            },
        )
        val raw = FrameCodec.encode(directFrame())
        val rejected = engine.onReceiveRaw(raw, 1_000L)
        assertTrue(rejected is ReceiveOutcome.Drop)
        assertEquals(DropReason.BAD_SIGNATURE, (rejected as ReceiveOutcome.Drop).reason)

        accept = true
        assertTrue("a verified retry must still deliver", engine.onReceiveRaw(raw, 1_000L) is ReceiveOutcome.Deliver)
        val replay = engine.onReceiveRaw(raw, 1_000L)
        assertEquals(DropReason.DUPLICATE, (replay as ReceiveOutcome.Drop).reason)
    }
}
