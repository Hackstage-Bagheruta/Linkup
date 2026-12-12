package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** AUDIT-3: v1 QR and own-QR import policy. */
class QrScanPolicyTest {
    private val me = Bytes8.fromHex("c3c3c3c3c3c3c3c3")
    private val friend = Bytes8.fromHex("a1a1a1a1a1a1a1a1")

    private fun pairV1(userId: Bytes8 = friend) = QrPayload.FriendPair(
        userId = userId,
        displayName = "Alex",
        version = 1,
    )

    private fun pairV2(userId: Bytes8 = friend) = QrPayload.FriendPair(
        userId = userId,
        displayName = "Alex",
        version = 2,
        x25519Pub = ByteArray(32) { 1 },
        ed25519Pub = ByteArray(32) { 2 },
        qrToken = ByteArray(16) { 3 },
    )

    @Test
    fun ownQrIsRefusedBeforeAnyPairing() {
        assertEquals(FriendQrDecision.OwnCode, QrScanPolicy.decide(pairV1(me), me))
        assertEquals(FriendQrDecision.OwnCode, QrScanPolicy.decide(pairV2(me), me))
    }

    @Test
    fun v1QrFromAnotherPhoneIsNotAdded() {
        assertEquals(FriendQrDecision.V1NeedsUpdate, QrScanPolicy.decide(pairV1(), me))
    }

    @Test
    fun v2QrFromAnotherPhoneStartsPairing() {
        val decision = QrScanPolicy.decide(pairV2(), me)
        assertTrue(decision is FriendQrDecision.PairV2)
        assertEquals(friend, (decision as FriendQrDecision.PairV2).payload.userId)
    }
}
