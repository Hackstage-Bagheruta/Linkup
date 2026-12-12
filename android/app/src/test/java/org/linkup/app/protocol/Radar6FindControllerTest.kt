package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Radar6FindController.WarmerColder

/**
 * RADAR-6 §Find pure state machine: LOC request cadence, high-accuracy GPS, warmer/colder trend,
 * arrival, vibration and the session counter. No Android types, so everything is deterministic.
 */
class Radar6FindControllerTest {
    @Test
    fun enterActivatesAndTheFirstTickRequestsLocAndHighAccuracyGps() {
        val find = Radar6FindController()
        assertFalse(find.isActive)
        assertNull(find.activePeer)

        find.enter("b2", 100L)
        assertTrue(find.isActive)
        assertEquals("b2", find.activePeer)
        assertEquals(1, find.sessionCount)

        val actions = find.tick(100L, 20.0)
        assertTrue("first tick asks for a fresh LOC", actions.requestLoc)
        assertTrue("Find keeps GPS at high accuracy", actions.gpsHighAccuracy)
        assertEquals(WarmerColder.NONE, actions.warmerColder)
        assertFalse(actions.shouldVibrate)
        assertEquals(1, actions.sessionCount)
    }

    @Test
    fun locRequestsFollowTheTwoSecondCadence() {
        val find = Radar6FindController()
        find.enter("b2", 0L)

        assertTrue("t=0", find.tick(0L, 20.0).requestLoc)
        assertFalse("t=1", find.tick(1L, 20.0).requestLoc)
        assertTrue("t=2", find.tick(2L, 20.0).requestLoc)
        assertFalse("t=3", find.tick(3L, 20.0).requestLoc)
        assertTrue("t=4", find.tick(4L, 20.0).requestLoc)
    }

    @Test
    fun exitStopsRequestsAndHighAccuracyGps() {
        val find = Radar6FindController()
        find.enter("b2", 0L)
        find.tick(0L, 20.0)

        find.exit()
        assertFalse(find.isActive)
        assertNull(find.activePeer)

        val idle = find.tick(10L, 5.0)
        assertFalse(idle.requestLoc)
        assertFalse(idle.gpsHighAccuracy)
        assertEquals(WarmerColder.NONE, idle.warmerColder)
        assertFalse(idle.shouldVibrate)
        assertEquals("session count survives exit", 1, idle.sessionCount)
    }

    @Test
    fun warmerWhenApproachingAndColderWhenMovingAway() {
        val find = Radar6FindController()
        find.enter("b2", 0L)

        assertEquals("first distance has no trend", WarmerColder.NONE, find.tick(0L, 20.0).warmerColder)
        assertEquals(WarmerColder.WARMER, find.tick(1L, 18.0).warmerColder)
        assertEquals(WarmerColder.COLDER, find.tick(2L, 19.0).warmerColder)
        assertEquals("sub-0.5 m jitter is steady", WarmerColder.NONE, find.tick(3L, 19.2).warmerColder)
    }

    @Test
    fun arrivesUnderTenMetresOrInsideTheHalo() {
        val close = Radar6FindController()
        close.enter("b2", 0L)
        assertEquals(WarmerColder.NONE, close.tick(0L, 12.0, haloM = 5.0).warmerColder)
        val arrival = close.tick(1L, 9.5, haloM = 5.0)
        assertEquals(WarmerColder.ARRIVED, arrival.warmerColder)
        assertTrue("arrival vibrates once", arrival.shouldVibrate)

        val halo = Radar6FindController()
        halo.enter("b2", 0L)
        // 30 m out, but the combined halo (32 m) covers the friend: already "arrived".
        assertEquals(WarmerColder.ARRIVED, halo.tick(0L, 30.0, haloM = 32.0).warmerColder)
    }

    @Test
    fun vibratesOncePerTwoMetresAndOnArrival() {
        val find = Radar6FindController()
        find.enter("b2", 0L)

        assertFalse(find.tick(0L, 20.0).shouldVibrate)
        assertTrue("2 m closer", find.tick(1L, 18.0).shouldVibrate)
        assertFalse(find.tick(2L, 17.0).shouldVibrate)
        assertTrue("another 2 m", find.tick(3L, 16.0).shouldVibrate)
        assertTrue("arrival transition", find.tick(4L, 9.0).shouldVibrate)
        assertFalse("arrival is announced once", find.tick(5L, 9.0).shouldVibrate)
    }

    @Test
    fun movingAwayRebasesTheVibrationStep() {
        val find = Radar6FindController()
        find.enter("b2", 0L)

        assertFalse(find.tick(0L, 20.0).shouldVibrate)
        assertTrue(find.tick(1L, 18.0).shouldVibrate)
        assertFalse("moving back out does not vibrate", find.tick(2L, 25.0).shouldVibrate)
        // Baseline is now 25 m; the next 2 m of approach counts from there.
        assertTrue(find.tick(3L, 23.0).shouldVibrate)
    }

    @Test
    fun fallsBackToRssiThenToTheCloseLabelWithoutADistance() {
        val find = Radar6FindController()
        find.enter("b2", 0L)

        assertEquals(WarmerColder.NONE, find.tick(0L, null, rssiDbm = -70).warmerColder)
        assertEquals(WarmerColder.WARMER, find.tick(1L, null, rssiDbm = -65).warmerColder)
        assertEquals(WarmerColder.COLDER, find.tick(2L, null, rssiDbm = -72).warmerColder)
        assertEquals(WarmerColder.WARMER, find.tick(3L, null, labelKind = "close").warmerColder)
    }

    @Test
    fun everyEnterStartsANewSession() {
        val find = Radar6FindController()
        find.enter("a1", 0L)
        find.exit()
        find.enter("b2", 5L)
        assertEquals(2, find.sessionCount)
        find.enter("c3", 6L)
        assertEquals("enter restarts even while active", 3, find.sessionCount)
        assertEquals("c3", find.activePeer)
    }
}
