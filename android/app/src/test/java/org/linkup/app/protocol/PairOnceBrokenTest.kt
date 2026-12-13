package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * PAIR-ONCE-BROKEN (7a355ed6) P0 — after two phones have paired once they cannot pair again
 * without wiping the app.
 *
 * Root cause under test: `PairingReplayStore.consumedTokenHashes` is a bare
 * `SHA-256(token) -> expiry` map (android/app/src/main/java/org/linkup/app/protocol/PairingEngine.kt:15,
 * :25, :32-34, :85-90; iOS ios/LinkUp/Protocol/PairingEngine.swift:202/:266/:275) with NO record of
 * which peer consumed the token. It survives an unpair, so a second pairing that presents the SAME
 * QR payload is refused as `used_token` and the UI says nothing.
 *
 * These tests replay the exact user story at the engine + persisted-replay-store level:
 *
 *   1. pair (round 1)     -- B shows a v=2 QR, A scans, SAS matches, both finalize
 *   2. unpair             -- the friend record is deleted, which is ALL the app does
 *                            (FriendDeletionCoordinator.removeFriend never touches PairingEngine /
 *                            PairingReplayStore)
 *   3. pair again         -- using the same QR payload, e.g. the friend re-shows the same code or
 *                            the initiator re-opens a saved/cached code
 *
 * `pairUnpairPairWithSameQrPayload` is the RED test: it MUST fail on 052cd7f.
 * `pairUnpairPairWithFreshToken` is the control: it passes today, which is exactly why the defect is
 * invisible (the app usually rotates the token, so only a reused payload shows the bug).
 * `aConsumedTokenIsStillRejectedForADifferentPeer` is the invariant the fix must NOT break.
 */
class PairOnceBrokenTest {

    @get:Rule
    val tmpDir = TemporaryFolder()

    private val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val cId = Bytes8.fromHex("c3c3c3c3c3c3c3c3")

    private class Engines(
        val a: PairingEngine,
        val b: PairingEngine,
        val replayB: File,
        val seedB: ByteArray,
        val xB: ByteArray,
    )

    private fun engines(label: String): Engines {
        val seedB = V13Crypto.generateEd25519Seed()
        val xB = V13Crypto.generateX25519PrivateKey()
        val replayB = File(tmpDir.root, "$label/pairing/replay_v1_b.dat")
        return Engines(
            a = PairingEngine(aId, V13Crypto.generateEd25519Seed(), V13Crypto.generateX25519PrivateKey(),
                clockSec = { nowSec }),
            b = PairingEngine(bId, seedB, xB, replayStore = PairingReplayStore(replayB), clockSec = { nowSec }),
            replayB = replayB, seedB = seedB, xB = xB,
        )
    }

    private var nowSec = 1_797_070_000L

    /** Builds B's v=2 QR payload for `token16`. */
    private fun qrOfB(b: PairingEngine, token16: ByteArray) =
        (QrPayloadCodec.parse(
            QrPayloadCodec.encodeFriendPairV2(bId, "Bella", b.ownX25519Pub, b.ownEd25519Pub, token16),
        ) as QrParseResult.Ok).payload as QrPayload.FriendPair

    /**
     * Runs one handshake where A scans [qr] and B is the responder.
     * Returns the outcome of B's FRIEND_REQ gate so the caller can assert on the drop reason.
     */
    private fun handshake(a: PairingEngine, b: PairingEngine, qr: QrPayload.FriendPair, label: String): FriendReqOutcome {
        val req = a.initiateFromV2Qr(qr, "Alex", nowSec = nowSec)
        val reqOutcome = b.onReceiveFriendReq(req, nowSec = nowSec)
        if (reqOutcome !is FriendReqOutcome.PromptAndAck) return reqOutcome

        nowSec += 1
        val ackOutcome = a.onReceiveFriendAck(reqOutcome.ackFrame, nowSec = nowSec)
        assertTrue("$label: A rejected B's FRIEND_ACK -> $ackOutcome", ackOutcome is FriendAckOutcome.ShowSas)
        assertEquals("$label: SAS mismatch", reqOutcome.prompt.sasCode,
            (ackOutcome as FriendAckOutcome.ShowSas).prompt.sasCode)

        nowSec += 2
        val confirm = a.onInitiatorUserConfirm(nowSec = nowSec, nowMs = nowSec * 1000L)
        assertNotNull("$label: A produced no FRIEND_CONFIRM", confirm)
        assertTrue("$label: B did not hold A's FRIEND_CONFIRM",
            b.onReceiveFriendConfirm(confirm!!, nowSec = nowSec) is FriendConfirmOutcome.HeldPendingConfirm)

        nowSec += 1
        val bDone = b.onResponderUserConfirm(nowSec = nowSec)
        assertTrue("$label: B did not complete -> $bDone", bDone is ResponderConfirmOutcome.Completed)
        val aDone = a.onReceiveReceipt((bDone as ResponderConfirmOutcome.Completed).receiptFrame, nowSec = nowSec)
        assertNotNull("$label: A did not finalize on B's RECEIPT", aDone)
        assertEquals("$label: A stored the wrong friend", bId, aDone!!.userId)
        return reqOutcome
    }

    // ---------------------------------------------------------------------------------------------
    // CONTROL: a freshly rotated token re-pairs fine. This passes on 052cd7f, which is why the bug
    // is invisible in the field unless the same QR payload is reused.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun pairUnpairPairWithFreshToken() {
        nowSec = 1_797_070_000L
        val e = engines("fresh")
        // Round 1 with B's first token.
        handshake(e.a, e.b, qrOfB(e.b, e.b.currentQrToken(nowSec).token16), "round 1")
        // Unpair: nothing to call -- the app does not touch the engine. Round 2 asks for a NEW token,
        // which currentQrToken() rotates because the first one is consumed.
        nowSec += 60
        val round2 = handshake(e.a, e.b, qrOfB(e.b, e.b.currentQrToken(nowSec).token16), "round 2")
        assertTrue("fresh token must re-pair", round2 is FriendReqOutcome.PromptAndAck)
    }

    // ---------------------------------------------------------------------------------------------
    // THE FIX, end to end: the same QR payload after an unpair, where the unpair does what the app
    // does (FriendDeletionCoordinator -> PairingEngine.onFriendUnpaired). This is the assertion that
    // failed on 052cd7f with "drop:used_token".
    // ---------------------------------------------------------------------------------------------
    @Test
    fun rePairAfterUnpairWithSameQrPayload() {
        nowSec = 1_797_070_000L
        val e = engines("same")
        val qr = qrOfB(e.b, e.b.currentQrToken(nowSec).token16)
        handshake(e.a, e.b, qr, "round 1")

        // Unpair: exactly what the app now does for the friend being removed.
        nowSec += 60
        e.b.onFriendUnpaired(aId, nowSec)

        // Re-pair with the SAME QR payload: the friend re-shows the same code, or the initiator
        // re-opens a saved/cached one.
        val round2 = handshake(e.a, e.b, qr, "round 2 (same QR payload)")
        assertTrue(
            "re-pairing with the same QR payload after an unpair must be allowed, got " +
                "'${round2.wireLabel}'",
            round2 is FriendReqOutcome.PromptAndAck,
        )
    }

    // ---------------------------------------------------------------------------------------------
    // Mechanism proof / regression guard: WITHOUT the unpair reset the same payload is still refused
    // `used_token`. This is the bug as it exists on 052cd7f, and it is what the reset above lifts.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun withoutTheUnpairResetTheSamePayloadIsStillRefused() {
        nowSec = 1_797_070_000L
        val e = engines("noreset")
        val qr = qrOfB(e.b, e.b.currentQrToken(nowSec).token16)
        handshake(e.a, e.b, qr, "round 1")

        nowSec += 60 // unpair, but skip onFriendUnpaired -> the 052cd7f behaviour
        val round2 = e.b.onReceiveFriendReq(
            e.a.initiateFromV2Qr(qr, "Alex", nowSec = nowSec), nowSec = nowSec,
        )
        assertEquals(
            "the peer-blind consumed-token cache is what breaks round 2",
            "drop:used_token", round2.wireLabel,
        )
    }

    // ---------------------------------------------------------------------------------------------
    // The reset must survive a restart: the release is persisted, not just in memory.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun theUnpairResetSurvivesARestart() {
        nowSec = 1_797_070_000L
        val e = engines("restart")
        val qr = qrOfB(e.b, e.b.currentQrToken(nowSec).token16)
        handshake(e.a, e.b, qr, "round 1")

        nowSec += 60
        e.b.onFriendUnpaired(aId, nowSec)

        // Re-open the replay file the way a restarted app does.
        val reloaded = PairingReplayStore(e.replayB)
        val token = qr.qrToken!!
        assertFalse("A's release must be persisted: A may present the token again",
            reloaded.isTokenConsumed(token, nowSec, byPeer = aId))
        assertTrue("C must still be refused after the restart",
            reloaded.isTokenConsumed(token, nowSec, byPeer = cId))
    }

    // ---------------------------------------------------------------------------------------------
    // FIELD DATA (two iPhones, 27103fb): on a FRESH pair S sends FRIEND_REQ, Q shows the six digits,
    // and the ACK never lands on S. These two tests separate that from the re-pair defect: on a fresh
    // pair NO pairing guard fires, so `used_token` / `prompt_busy` are not behind the field symptom --
    // the ACK simply never reaches the initiator. What DOES silently swallow an ACK that does arrive
    // late is `unknown_req` (the initiator's session is already gone), which is why S only ever sees
    // the role-swap timeout message.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun aFreshPairIsNotBlockedByAnyGuard() {
        nowSec = 1_797_070_000L
        val e = engines("fresh-unblocked")
        val qr = qrOfB(e.b, e.b.currentQrToken(nowSec).token16)

        val req = e.a.initiateFromV2Qr(qr, "Alex", nowSec = nowSec)
        val first = e.b.onReceiveFriendReq(req, nowSec = nowSec)
        assertTrue(
            "a fresh pair must not hit used_token/prompt_busy, got '${first.wireLabel}'",
            first is FriendReqOutcome.PromptAndAck,
        )
        // And the ACK the responder emits is accepted by the initiator: the engine side is sound, so
        // the field failure is delivery of this frame, not a guard.
        val ack = e.a.onReceiveFriendAck((first as FriendReqOutcome.PromptAndAck).ackFrame, nowSec = nowSec + 1)
        assertTrue("the responder's ACK must be accepted on a fresh pair, got $ack", ack is FriendAckOutcome.ShowSas)
    }

    @Test
    fun anAckForARetiredInitiatorSessionIsDroppedUnknownReq() {
        nowSec = 1_797_070_000L
        val e = engines("unknown-req")
        val req = e.a.initiateFromV2Qr(qrOfB(e.b, e.b.currentQrToken(nowSec).token16), "Alex", nowSec = nowSec)
        val ackFrame = (e.b.onReceiveFriendReq(req, nowSec = nowSec) as FriendReqOutcome.PromptAndAck).ackFrame

        // The initiator's session goes away (cancelled / retired) while the responder still shows SAS.
        e.a.onInitiatorUserDecline()
        // The responder's ACK then arrives within its TTL and is silently discarded. This is the only
        // guard that can swallow a real ACK, and it needs the session to be gone -- on a fresh pair the
        // session is present (see aFreshPairIsNotBlockedByAnyGuard), so a fresh pair's lost ACK is
        // transport, not this guard.
        val late = e.a.onReceiveFriendAck(ackFrame, nowSec = nowSec + 1)
        assertEquals("an ACK for a retired initiator session is dropped as unknown_req",
            "drop:unknown_req", late.wireLabel)
    }

    @Test
    fun theInitiatorAckTimeoutIsAttributedToTheInitiator() {
        nowSec = 1_797_070_000L
        val e = engines("timeout-role")
        e.a.initiateFromV2Qr(qrOfB(e.b, e.b.currentQrToken(nowSec).token16), "Alex", nowSec = nowSec)
        nowSec += 31
        val events = e.a.tickTimeouts(nowSec)
        assertEquals(1, events.size)
        assertEquals("the timeout must be attributed to the INITIATOR, not to the responder",
            PairingPromptState.Role.INITIATOR_A, events[0].role)
    }

    /**
     * Task 632ae482 (iphonepack) owns the wording of the initiator ACK timeout, which today tells the
     * user "The other person needs to update or scan your QR." -- a role swap, since the initiator is
     * the one who scanned. This test is the acceptance check for that fix; it is ignored here so this
     * branch does not duplicate or block on it. Enable it when 632ae482 lands.
     */
    @org.junit.Ignore("632ae482 owns the copy: the initiator timeout must name the ACK, not a role swap")
    @Test
    fun initiatorAckTimeoutNamesTheRealFailure() {
        nowSec = 1_797_070_000L
        val e = engines("copy")
        e.a.initiateFromV2Qr(qrOfB(e.b, e.b.currentQrToken(nowSec).token16), "Alex", nowSec = nowSec)
        nowSec += 31
        val msg = e.a.tickTimeouts(nowSec)[0].message
        assertFalse("must not tell the user to swap roles: $msg", msg.contains("scan your QR", ignoreCase = true))
        assertTrue("must name the missing acknowledgement: $msg", msg.contains("ACK", ignoreCase = true) ||
            msg.contains("confirm", ignoreCase = true) || msg.contains("respond", ignoreCase = true))
    }

    // ---------------------------------------------------------------------------------------------
    // A replay file written by an older build (3-field T records, no peer binding) must still load.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun aLegacyReplayFileStillLoads() {
        nowSec = 1_797_070_000L
        val f = File(tmpDir.root, "legacy/pairing/replay_v1_b.dat").also { it.parentFile.mkdirs() }
        val token = V13Crypto.randomBytes(16, java.security.SecureRandom())
        f.writeText("LINKUP_PAIRING_REPLAY_V1\nT|" + PairingReplayStore.tokenHashHex(token) +
            "|" + (nowSec + 600) + "\nT|" + "00".repeat(32) + "|bad\n")
        val store = PairingReplayStore(f)
        assertTrue("legacy 3-field record must still be honoured", store.isTokenConsumed(token, nowSec))
    }

    // ---------------------------------------------------------------------------------------------
    // SECURITY INVARIANT the fix must keep: a token consumed by peer X must NOT become usable by a
    // different peer Y. Otherwise anyone who captured B's QR could pair with B by replaying it.
    // ---------------------------------------------------------------------------------------------
    @Test
    fun aConsumedTokenIsStillRejectedForADifferentPeer() {
        nowSec = 1_797_070_000L
        val e = engines("other")
        val qr = qrOfB(e.b, e.b.currentQrToken(nowSec).token16)
        handshake(e.a, e.b, qr, "A with B")

        // A is unpaired, so A may re-pair from the same payload...
        nowSec += 60
        e.b.onFriendUnpaired(aId, nowSec)

        // ...but a stranger C who swept the same QR payload must STILL be refused. This is why the
        // release flags the entry instead of deleting it.
        val c = PairingEngine(cId, V13Crypto.generateEd25519Seed(), V13Crypto.generateX25519PrivateKey(),
            clockSec = { nowSec })
        val cOutcome = e.b.onReceiveFriendReq(c.initiateFromV2Qr(qr, "Carol", nowSec = nowSec), nowSec = nowSec)
        assertEquals("a token consumed by peer A must still refuse peer C after A's unpair",
            "drop:used_token", cOutcome.wireLabel)
    }
}
