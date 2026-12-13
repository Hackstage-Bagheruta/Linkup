package org.linkup.app.uwbspike

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): the out-of-band session bootstrap.
 *
 * `androidx.core.uwb` wants a session id, two UWB addresses and key material, and the QR carries one
 * 16-byte identifier. [UwbSpikeSessionPlanFactory.derive] must therefore be **symmetric**: phone A
 * deriving from `(a, b)` and phone B from `(b, a)` have to agree on every field except which address
 * is theirs. This test is the only proof of that which does not need two phones.
 */
class UwbSpikeSessionPlanTest {

    private fun id(seed: Int) = ByteArray(UwbSpikePayloadCodec.SESSION_ID_BYTES) { (seed * 31 + it).toByte() }

    private fun derived(own: ByteArray, peer: ByteArray): UwbSpikeSessionPlan {
        val result = UwbSpikeSessionPlanFactory.derive(own, peer)
        assertTrue("expected a plan, got $result", result is UwbSpikeSessionPlanFactory.PlanResult.Derived)
        return (result as UwbSpikeSessionPlanFactory.PlanResult.Derived).plan
    }

    @Test
    fun theTwoSidesOfOnePairDeriveMirroredPlans() {
        val phoneA = id(1)
        val phoneB = id(2)

        val planA = derived(phoneA, phoneB)
        val planB = derived(phoneB, phoneA)

        assertEquals("one session id for the pair", planA.sessionId, planB.sessionId)
        assertTrue("one key for the pair", planA.sessionKey.contentEquals(planB.sessionKey))
        assertTrue("A's peer is B itself", planA.peerAddress.contentEquals(planB.ownAddress))
        assertTrue("B's peer is A itself", planB.peerAddress.contentEquals(planA.ownAddress))
        assertNotEquals("the two addresses must differ", planA.ownAddressHex, planA.peerAddressHex)
        assertEquals(UwbSpikeSessionPlan.SpikeRole.CONTROLLER, planA.role)
        assertEquals(UwbSpikeSessionPlan.SpikeRole.CONTROLEE, planB.role)
    }

    @Test
    fun theRoleFollowsTheStableOrderNotTheScannedSide() {
        // The lower identifier is the controller whether it was shown first or scanned first. The
        // order is the hex order, so it is computed here instead of assumed.
        val one = id(1)
        val two = id(9)
        val lower = if (one.toHexForTest() < two.toHexForTest()) one else two
        val higher = if (lower === one) two else one

        assertEquals(UwbSpikeSessionPlan.SpikeRole.CONTROLLER, derived(lower, higher).role)
        assertEquals(UwbSpikeSessionPlan.SpikeRole.CONTROLEE, derived(higher, lower).role)
        // Same pairing, opposite presentation orders: one session, mirrored sides.
        assertEquals(derived(lower, higher).sessionId, derived(higher, lower).sessionId)
    }

    @Test
    fun theDerivedMaterialHasTheShapesUwbRequires() {
        val plan = derived(id(3), id(4))
        assertTrue("session id is a positive Int", plan.sessionId > 0)
        assertNotEquals("a zero session id is not a session", 0, plan.sessionId)
        assertEquals(8, plan.ownAddress.size)
        assertEquals(8, plan.peerAddress.size)
        assertEquals(16, plan.sessionKey.size)
        assertEquals(UwbSpikePayloadCodec.checksumHex(id(4)), plan.peerFingerprint)
    }

    @Test
    fun rangingAgainstThisPhonesOwnCodeIsRefused() {
        val own = id(5)
        val result = UwbSpikeSessionPlanFactory.derive(own, own.copyOf())
        assertTrue(result is UwbSpikeSessionPlanFactory.PlanResult.Refused)
        assertEquals(
            UwbSpikeSessionPlanFactory.PlanRefusal.PEER_IS_SELF,
            (result as UwbSpikeSessionPlanFactory.PlanResult.Refused).refusal,
        )
    }

    @Test
    fun aWrongSizedIdentifierIsRefused() {
        val result = UwbSpikeSessionPlanFactory.derive(id(6), ByteArray(8) { it.toByte() })
        assertTrue(result is UwbSpikeSessionPlanFactory.PlanResult.Refused)
        assertEquals(
            UwbSpikeSessionPlanFactory.PlanRefusal.BAD_SESSION_ID,
            (result as UwbSpikeSessionPlanFactory.PlanResult.Refused).refusal,
        )
    }

    @Test
    fun differentPairsDoNotCollide() {
        val first = derived(id(1), id(2))
        val second = derived(id(1), id(7))
        assertNotEquals(first.sessionId, second.sessionId)
        assertNotEquals(first.ownAddressHex + first.peerAddressHex, second.ownAddressHex + second.peerAddressHex)
        assertNotEquals(
            first.sessionKey.toHexForTest(),
            second.sessionKey.toHexForTest(),
        )
    }

    private fun ByteArray.toHexForTest(): String = joinToString("") { "%02x".format(it) }
}
