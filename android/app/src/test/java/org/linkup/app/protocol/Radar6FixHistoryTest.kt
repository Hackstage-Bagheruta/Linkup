package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * RADAR-6 r6 RAM-only fix history: weighted smoothing, TTL, the 10 s window, the moving-reset and
 * per-peer isolation. The math is [Radar6.smoothFixes]; these tests prove the store feeds it
 * correctly and that nothing is persisted.
 */
class Radar6FixHistoryTest {
    @Test
    fun weightedSmoothingUsesOneOverAccuracySquaredWithTheCorrelatedFloor() {
        val history = Radar6FixHistory()
        history.add(43.965850, 28.64305, 10.0, 100L)
        history.add(43.965940, 28.64305, 5.0, 101L)

        val sm = history.smoothed(nowSec = 101L)
        assertNotNull(sm)
        // (0.01 * 43.965850 + 0.04 * 43.965940) / 0.05 = 43.965922
        assertEquals(43.965922, sm!!.lat, 1e-6)
        assertEquals(28.64305, sm.lon, 1e-9)
        // 1/sqrt(0.05) = 4.47 m, but correlated GPS errors keep the newest 5 m.
        assertEquals(5.0, sm.accuracyM, 1e-9)
        assertEquals(2, sm.samples)
        assertFalse(sm.reset)
    }

    @Test
    fun newestFixCountsWithinTtlThenDisappears() {
        val history = Radar6FixHistory()
        history.add(43.965850, 28.64305, 8.0, 100L)

        val fresh = history.smoothed(nowSec = 105L)
        assertNotNull(fresh)
        assertEquals(8.0, fresh!!.accuracyM, 1e-9)
        assertEquals(1, fresh.samples)

        // A 30 s proximity-cadence fix is still a point while inside the 45 s peer TTL.
        assertNotNull("30 s <= peer TTL 45 s", history.smoothed(nowSec = 130L))
        // ... and gone once it passes the TTL.
        assertNull("46 s > peer TTL 45 s", history.smoothed(nowSec = 146L))
        // The own fix uses the caller's 10 s TTL.
        assertNotNull(history.smoothed(nowSec = 109L, maxAgeSec = Radar3.OWN_FIX_MAX_AGE_SEC))
        assertNull(history.smoothed(nowSec = 111L, maxAgeSec = Radar3.OWN_FIX_MAX_AGE_SEC))
    }

    @Test
    fun tenSecondWindowIsHistoryOnlyRelativeToTheNewestFix() {
        val history = Radar6FixHistory()
        history.add(43.965850, 28.64305, 5.0, 100L)
        history.add(43.96638959296355, 28.64305, 10.0, 118L)

        val sm = history.smoothed(nowSec = 120L)
        assertNotNull(sm)
        // The 100 s sample is 18 s older than the newest -> outside the 10 s window.
        assertEquals(1, sm!!.samples)
        assertEquals(43.96638959296355, sm.lat, 1e-9)
        assertEquals(10.0, sm.accuracyM, 1e-9)
        assertFalse(sm.reset)
    }

    @Test
    fun aJumpOverThreeAccuraciesResetsTheHistory() {
        val history = Radar6FixHistory()
        history.add(43.96589496608029, 28.64305, 10.0, 100L)
        history.add(43.967693609292134, 28.64305, 10.0, 103L)

        val sm = history.smoothed(nowSec = 105L)
        assertNotNull(sm)
        assertTrue("200 m jump resets the average", sm!!.reset)
        // RADAR-6d: the fix discarded by the reset does not count towards `samples` (core 7e7e352).
        assertEquals(1, sm.samples)
        assertEquals(43.967693609292134, sm.lat, 1e-9)
        assertEquals(10.0, sm.accuracyM, 1e-9)
    }

    @Test
    fun peersAreIsolatedAndClearIsScoped() {
        val history = Radar6FixHistory()
        history.add(43.965850, 28.64305, 5.0, 100L)
        history.add("a1", 43.965850, 28.64305, 6.0, 100L)
        history.add("b2", 43.965850, 28.64305, 7.0, 100L)

        assertNotNull(history.smoothed(nowSec = 100L))
        assertNotNull(history.smoothed("a1", nowSec = 100L))
        assertNotNull(history.smoothed("b2", nowSec = 100L))

        history.clear("a1")
        assertNull(history.smoothed("a1", nowSec = 100L))
        assertNotNull(history.smoothed("b2", nowSec = 100L))
        assertNotNull("clearing a peer keeps the own history", history.smoothed(nowSec = 100L))

        history.clearAll()
        assertNull(history.smoothed(nowSec = 100L))
        assertNull(history.smoothed("b2", nowSec = 100L))
    }

    @Test
    fun historySnapshotsAreCopiesOldestFirst() {
        val history = Radar6FixHistory()
        history.add("b2", 43.965850, 28.64305, 6.0, 102L)
        history.add("b2", 43.965860, 28.64305, 6.0, 100L)

        val snapshot = history.history("b2")
        assertEquals(2, snapshot.size)
        assertEquals(100L, snapshot[0].at)
        assertEquals(102L, snapshot[1].at)
        assertEquals(emptyList<Radar6.Fix>(), history.history("nobody"))

        // A snapshot is a copy: later samples do not mutate what a caller already holds.
        history.add("b2", 43.965870, 28.64305, 6.0, 103L)
        assertEquals(2, snapshot.size)
        assertEquals(3, history.history("b2").size)
    }

    @Test
    fun historyIsPrunedToTheWindowAndStaysBounded() {
        val history = Radar6FixHistory()
        for (second in 0 until 40) {
            history.add("b2", 43.965850, 28.64305, 5.0, second.toLong())
        }
        // Newest = 39 s; only 29..39 (11 samples) are inside the 10 s window.
        assertEquals(11, history.smoothed("b2", nowSec = 39L)!!.samples)
        assertTrue(history.history("b2").size <= Radar6FixHistory.MAX_SAMPLES)
    }

    @Test
    fun storesNothingButInMemoryNumbers() {
        // RAM only: no file, SharedPreferences, Context or serialization fields exist.
        val forbidden = listOf("File", "Preferences", "Context", "OutputStream", "Serializable")
        for (field in Radar6FixHistory::class.java.declaredFields) {
            val type = field.type.name
            assertTrue(
                "field ${field.name} of type $type must not persist",
                forbidden.none { type.contains(it) },
            )
        }
    }
}
