package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * QR-PAIR-FIX ("QR-code pairing doesn't work well"), mirrors iOS `QRPairingFixTests`.
 *
 * Crossed scans: when both people scan each other's QR, each phone answered the other's FRIEND_REQ and kept
 * its own, and the prompt shows the responder role first, so the two phones showed the SAS of two DIFFERENT
 * transcripts and the codes never matched. Now one transcript survives on both phones (lower user_id wins).
 * Also: scanning the same QR twice no longer orphans the live request.
 */
class QrPairingFixTest {
    private val lowId = Bytes8.fromHex("1111111111111111")
    private val highId = Bytes8.fromHex("e222222222222222")

    private fun engine(id: Bytes8, now: () -> Long) =
        PairingEngine(id, V13Crypto.generateEd25519Seed(), V13Crypto.generateX25519PrivateKey(), clockSec = now)

    private fun qrOf(e: PairingEngine, name: String, nowSec: Long): QrPayload.FriendPair {
        val tok = e.currentQrToken(nowSec)
        val uri = QrPayloadCodec.encodeFriendPairV2(e.ownUserId, name, e.ownX25519Pub, e.ownEd25519Pub, tok.token16)
        return (QrPayloadCodec.parse(uri) as QrParseResult.Ok).payload as QrPayload.FriendPair
    }

    @Test
    fun tieBreakIsDeterministicSymmetricAndUnsigned() {
        assertTrue(PairingEngine.initiatorWinsCrossedScan(lowId, highId))
        assertFalse(PairingEngine.initiatorWinsCrossedScan(highId, lowId))
        // 0x80 is negative as a signed byte; the order must still be unsigned (same as the SAS salt).
        assertTrue(PairingEngine.initiatorWinsCrossedScan(lowId, Bytes8.fromHex("8000000000000001")))
    }

    @Test
    fun crossedScansKeepOneTranscriptAndBothPhonesShowTheSameCode() {
        val now = 1_797_080_000L
        val x = engine(lowId) { now }
        val y = engine(highId) { now }
        val qrX = qrOf(x, "Xena", now)
        val qrY = qrOf(y, "Yuri", now)
        val reqFromX = x.initiateFromV2Qr(qrY, "Xena", nowSec = now)
        val reqFromY = y.initiateFromV2Qr(qrX, "Yuri", nowSec = now)

        // X (lower id) keeps its own transcript; its token is not consumed.
        assertEquals("drop:prompt_busy", x.onReceiveFriendReq(reqFromY, nowSec = now + 1).wireLabel)
        assertNotNull(x.outboundReqMsgId(highId))
        assertNull(x.activePrompt(now + 1))

        // Y answers X's request and retires its own session.
        val yRes = y.onReceiveFriendReq(reqFromX, nowSec = now + 1) as FriendReqOutcome.PromptAndAck
        assertNull("Y's losing session must be retired", y.outboundReqMsgId(lowId))

        val xSas = x.onReceiveFriendAck(yRes.ackFrame, nowSec = now + 2) as FriendAckOutcome.ShowSas
        assertEquals("both phones must show the same code", yRes.prompt.sasCode, xSas.prompt.sasCode)
        assertEquals(PairingPromptState.Role.RESPONDER_B, y.activePrompt(now + 2)!!.role)
        assertEquals(PairingPromptState.Role.INITIATOR_A, x.activePrompt(now + 2)!!.role)

        // Pairing completes on BOTH phones.
        assertTrue(y.onResponderUserConfirm(nowSec = now + 3) is ResponderConfirmOutcome.WaitingForPeerConfirm)
        val confirm = x.onInitiatorUserConfirm(nowSec = now + 4)!!
        val yDone = y.onReceiveFriendConfirm(confirm, nowSec = now + 5) as FriendConfirmOutcome.Completed
        assertEquals(lowId, yDone.friend.userId)
        assertEquals(highId, x.onReceiveReceipt(yDone.receiptFrame, nowSec = now + 6)!!.userId)
    }

    @Test
    fun crossedScansConvergeWhateverTheArrivalOrder() {
        val now = 1_797_081_000L
        val x = engine(lowId) { now }
        val y = engine(highId) { now }
        val reqFromX = x.initiateFromV2Qr(qrOf(y, "Yuri", now), "Xena", nowSec = now)
        val reqFromY = y.initiateFromV2Qr(qrOf(x, "Xena", now), "Yuri", nowSec = now)
        val yRes = y.onReceiveFriendReq(reqFromX, nowSec = now + 1) as FriendReqOutcome.PromptAndAck
        assertEquals("drop:prompt_busy", x.onReceiveFriendReq(reqFromY, nowSec = now + 2).wireLabel)
        val xSas = x.onReceiveFriendAck(yRes.ackFrame, nowSec = now + 3) as FriendAckOutcome.ShowSas
        assertEquals(yRes.prompt.sasCode, xSas.prompt.sasCode)
    }

    @Test
    fun answeredSessionRefusesALateRequestEvenForTheHigherId() {
        val now = 1_797_082_000L
        val x = engine(lowId) { now }
        val y = engine(highId) { now }
        val qrY = qrOf(y, "Yuri", now)
        val reqFromY = y.initiateFromV2Qr(qrOf(x, "Xena", now), "Yuri", nowSec = now)
        val xRes = x.onReceiveFriendReq(reqFromY, nowSec = now + 1) as FriendReqOutcome.PromptAndAck
        assertTrue(y.onReceiveFriendAck(xRes.ackFrame, nowSec = now + 2) is FriendAckOutcome.ShowSas)
        val lateFromX = x.initiateFromV2Qr(qrY, "Xena", nowSec = now + 3)
        assertEquals("drop:prompt_busy", y.onReceiveFriendReq(lateFromX, nowSec = now + 4).wireLabel)
        assertEquals(PairingPromptState.Role.INITIATOR_A, y.activePrompt(now + 4)!!.role)
    }

    @Test
    fun deadOutboundSessionDoesNotBlockTheFriendsRequest() {
        val now = 1_797_083_000L
        val x = engine(lowId) { now }
        val y = engine(highId) { now }
        x.initiateFromV2Qr(qrOf(y, "Yuri", now), "Xena", nowSec = now)
        val reqFromY = y.initiateFromV2Qr(qrOf(x, "Xena", now + 40), "Yuri", nowSec = now + 40)
        assertTrue(x.onReceiveFriendReq(reqFromY, nowSec = now + 41) is FriendReqOutcome.PromptAndAck)
    }

    @Test
    fun scanDecisionGuardsDoubleScanAndScanningAFriendWhoIsAlreadyAddingYou() {
        val now = 1_797_084_000L
        val a = engine(lowId) { now }
        val b = engine(highId) { now }
        val qrB = qrOf(b, "Bea", now)
        assertEquals(PairingScanDecision.START, a.scanDecision(highId, qrB.qrToken!!, now))
        val req = a.initiateFromV2Qr(qrB, "Ana", nowSec = now)
        assertEquals(req.msgId, a.outboundReqMsgId())
        assertEquals(PairingScanDecision.ALREADY_WAITING, a.scanDecision(highId, qrB.qrToken!!, now + 10))
        assertEquals(PairingScanDecision.START, a.scanDecision(highId, ByteArray(16) { 7 }, now + 10))
        assertEquals(PairingScanDecision.START, a.scanDecision(highId, qrB.qrToken!!, now + 31))

        assertTrue(b.onReceiveFriendReq(req, nowSec = now + 1) is FriendReqOutcome.PromptAndAck)
        val qrA = qrOf(a, "Ana", now + 2)
        assertEquals(PairingScanDecision.ALREADY_RESPONDING, b.scanDecision(lowId, qrA.qrToken!!, now + 2))
    }

    @Test
    fun retiredOrCancelledRequestCanBePurgedFromTheOutbox() {
        val now = 1_797_085_000L
        val a = engine(lowId) { now }
        val b = engine(highId) { now }
        val relay = RelayEngine(ownUserId = lowId, orgKeyStore = OrgKeyStore(), clockSec = { now })
        val req = a.initiateFromV2Qr(qrOf(b, "Bea", now), "Ana", nowSec = now)
        relay.enqueueDirectFrame(req, nowSec = now)
        assertTrue(relay.eligibleFramesFor(highId, now).any { it.frame.msgId == req.msgId })
        assertTrue(relay.removeQueuedFrame(req.msgId))
        assertFalse(relay.eligibleFramesFor(highId, now).any { it.frame.msgId == req.msgId })
        assertFalse(relay.removeQueuedFrame(req.msgId))
    }
}
