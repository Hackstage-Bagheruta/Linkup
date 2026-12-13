package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Android Radar6 app-side (8d6f4fed): the F1 hysteresis store must survive BETWEEN frames.
 *
 * LOC-FUSE §9 F1: "Hysteresis per friend, one step per radar tick (`rssiContradictionStep`): enter
 * after 2 consecutive contradicted ticks, stay while the last contradiction is ≤ 10 s old."
 *
 * Before this, every frame recomputed the instantaneous rule, so one weak rebound handed the plot
 * back to the confidently-wrong indoor GPS — the 27–54 flaps/hour the Halo log showed. These tests
 * fail on the old per-frame behaviour (see `heldStateChangesThePlot`).
 */
class Radar6ContradictionTrackerTest {

    @Test
    fun stateSurvivesFramesAndReleasesAfterTheWindow() {
        val tracker = Radar6ContradictionTracker()
        val peer = "a1a1a1a1a1a1a1a1"

        // tick 1: contradicted, but F1 needs two consecutive ticks to enter.
        tracker.step(now = 1000, instant = mapOf(peer to true))
        assertFalse("1 contradicted tick must not be active yet", tracker.active(peer))
        assertEquals(1, tracker.snapshot()[peer]?.streak ?: -1)

        // tick 2: second consecutive contradiction -> entered.
        tracker.step(now = 1001, instant = mapOf(peer to true))
        assertTrue("2 consecutive ticks must enter", tracker.active(peer))

        // ticks 3..4: the RSSI rebounds (instantaneous rule false) but the hold must survive.
        tracker.step(now = 1005, instant = mapOf(peer to false))
        assertTrue("the hold must survive a rebound inside the 10 s window", tracker.active(peer))
        tracker.step(now = 1011, instant = mapOf(peer to false))
        assertTrue("10 s after the last contradiction is still held (<= 10 s)", tracker.active(peer))

        // tick 5: 11 s of no contradiction -> released.
        tracker.step(now = 1012, instant = mapOf(peer to false))
        assertFalse("the hold must release after the 10 s window", tracker.active(peer))
        assertEquals(0, tracker.snapshot()[peer]?.streak ?: -1)
        assertNull(tracker.snapshot()[peer]?.lastAt)
    }

    @Test
    fun heldStateChangesThePlot() {
        // Sala Halo shape: phones ~2 m apart but the indoor GPS says 180 m, RSSI weak enough this
        // frame that the INSTANTANEOUS rule says "keeps GPS".
        val own = Radar6.OwnFix(lat = 44.4752, lon = 26.069, accuracyM = 5.0, age = 1)
        val peer = Radar6.PeerFix(lat = 44.4752, lon = 26.071267, accuracyM = 5.0, rxAt = 999)

        fun plot(contradicted: Boolean?): Radar6Plot.Point = Radar6.plotR6(
            now = 1000,
            own = own,
            peer = peer,
            rssiDistanceM = 4.0,
            rssiDbm = -90.0,
            rssiAgeSec = 1.0,
            rssiContradicted = contradicted,
        ) as Radar6Plot.Point

        // Old behaviour (no hold): the weak frame hands the plot back to the wrong GPS.
        val instantOnly = plot(null)
        assertFalse("instantaneous rule keeps the GPS on a weak frame", instantOnly.rssiOverride)
        assertTrue("the GPS distance is what gets printed", instantOnly.label.endsWith(" m"))

        // Held state from the previous frames: the same frame keeps the friend "close by".
        val held = plot(true)
        assertTrue("the held state must keep the override across frames", held.rssiOverride)
        assertFalse("no bearing while contradicted (F2)", held.bearingKnown)
        assertEquals("close by", held.label)
        assertEquals("close", held.labelKind)
        assertEquals(4.0, held.distanceM, 1e-9)

        // ... and the hold is what the tracker produces: strong frame, then the weak one.
        val tracker = Radar6ContradictionTracker()
        val hex = "b2b2b2b2b2b2b2b2"
        assertFalse(tracker.step(1000, mapOf(hex to true))[hex]!!)
        assertTrue("entered on the second contradicted tick", tracker.step(1001, mapOf(hex to true))[hex]!!)
        val weakTick = tracker.step(1002, mapOf(hex to false))
        assertTrue("tracker keeps the hold on the weak frame", weakTick[hex]!!)
        assertTrue(plot(tracker.active(hex)).rssiOverride)
    }

    @Test
    fun perFriendIsolationAndPruning() {
        val tracker = Radar6ContradictionTracker()
        val a = "aaaaaaaaaaaaaaaa"
        val b = "bbbbbbbbbbbbbbbb"
        tracker.step(2000, mapOf(a to true, b to true))
        tracker.step(2001, mapOf(a to true, b to true))
        assertTrue(tracker.active(a))
        assertTrue(tracker.active(b))

        // B is no longer plotted (unpaired): it must not keep a stale flag alive.
        tracker.step(2002, mapOf(a to true))
        assertTrue(tracker.active(a))
        assertFalse("a pruned friend must not stay contradicted", tracker.active(b))
        assertFalse("an unknown friend is never contradicted", tracker.active("cccccccccccccccc"))

        // A keeps its own streak while B is gone (one state per friend, no shared counter).
        assertEquals(3, tracker.snapshot()[a]?.streak ?: -1)
    }

    @Test
    fun activeBeforeAnyStepIsFalse() {
        assertFalse(Radar6ContradictionTracker().active("a1a1a1a1a1a1a1a1"))
    }
}
