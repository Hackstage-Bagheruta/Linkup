package org.linkup.app.protocol

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-07, review finding): the coalesced seen-set write was only forced out by a *later*
 * mutation or by `flushSeenPersistence()` from the service's stop/destroy path.
 *
 * Rares' point: "deferred" therefore meant "whenever the next frame happens to arrive", which is unbounded
 * in both directions — a quiet stretch followed by a process kill (kill skips `onDestroy`) lost the last
 * window of dedup state completely, and continuous traffic could postpone the write for as long as the
 * traffic lasted. The fix arms a one-shot deadline when the set first goes dirty, so the worst case is one
 * coalescing interval, and the write happens off the engine monitor.
 *
 * These tests drive the [SeenPersistDeadline] seam directly with a fake scheduler: "the deadline elapsed" is
 * an explicit test step, so no test sleeps and the one-outstanding-deadline property is observable.
 */
class RelayEngineSeenPersistDeadlineTest {

    private class CountingPersistence : SeenSetPersistence {
        val saves = ArrayList<Map<Bytes8, Long>>()
        override fun load(nowSec: Long): Map<Bytes8, Long> = emptyMap()
        override fun save(entries: Map<Bytes8, Long>) {
            saves.add(LinkedHashMap(entries))
        }
    }

    /** Records what was armed; [fireAll]/[fireNext] are "the delay elapsed". */
    private class FakeDeadline : SeenPersistDeadline {
        val scheduled = ArrayList<Long>()
        private val actions = ArrayDeque<() -> Unit>()

        override fun schedule(delayMs: Long, action: () -> Unit) {
            scheduled.add(delayMs)
            actions.addLast(action)
        }

        fun hasPending(): Boolean = actions.isNotEmpty()

        fun fireNext() {
            val next = actions.removeFirstOrNull() ?: return
            next()
        }

        fun fireAll() {
            while (hasPending()) fireNext()
        }
    }

    /** A valid own id: RelayEngine rejects the all-zero user_id. */
    private fun id(n: Int) = Bytes8(byteArrayOf(9, 0, 0, 0, 0, 0, 0, n.toByte()))

    @Test
    fun theDeferredWriteFiresOnTheDeadlineWithNoFurtherMutation() {
        var now = 1_797_000_000L
        val store = CountingPersistence()
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )

        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L) // first write is immediate
        assertEquals(1, store.saves.size)

        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L) // inside the window: deferred
        assertEquals(1, store.saves.size)
        assertEquals("one deadline armed", 1, deadline.scheduled.size)
        assertEquals("armed for the end of the window", 2_000L, deadline.scheduled.single())
        assertFalse("nothing on disk yet", store.saves.last().containsKey(id(2)))

        // The deadline elapses with no further traffic at all — the killer case.
        deadline.fireAll()
        assertEquals(2, store.saves.size)
        assertTrue("the deferred entry landed", store.saves.last().containsKey(id(2)))
        assertFalse("nothing left outstanding", engine.flushSeenPersistence())
    }

    @Test
    fun continuousTrafficKeepsExactlyOneOutstandingDeadline() {
        val now = 1_797_000_000L // a busy second: 50 frames, no clock movement
        val store = CountingPersistence()
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L)
        for (i in 2..50) engine.preseedSeen(listOf(id(i)), expiresAtSec = now + 600L)

        assertEquals("a deadline per frame would postpone the write forever", 1, deadline.scheduled.size)
        deadline.fireAll()
        assertEquals(2, store.saves.size)
        assertEquals("one deadline, one write, the whole set (id 1 + ids 2..50)", 50, store.saves.last().size)
    }

    @Test
    fun theDeadlineIsArmedForTheRemainingWindowNotAFullInterval() {
        var now = 1_797_000_000L
        val store = CountingPersistence()
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L) // immediate write
        now += 1 // one second into the window
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L)
        assertEquals("the remaining second, not a fresh two", 1_000L, deadline.scheduled.single())
    }

    @Test
    fun aDeadlineThatFiresAfterTheStopFlushIsANoOp() {
        val now = 1_797_000_000L
        val store = CountingPersistence()
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L)
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L)
        assertEquals(1, store.saves.size)

        assertTrue("the service stop path flushes", engine.flushSeenPersistence())
        assertEquals(2, store.saves.size)

        // The already-armed deadline still runs (removeCallbacks races a dequeued runnable).
        deadline.fireAll()
        assertEquals("no duplicate write", 2, store.saves.size)
    }

    @Test
    fun aNewDeferralAfterTheDeadlineFiredArmsAFreshDeadline() {
        val now = 1_797_000_000L
        val store = CountingPersistence()
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L)
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L)
        deadline.fireAll()
        assertEquals(1, deadline.scheduled.size)

        engine.preseedSeen(listOf(id(3)), expiresAtSec = now + 600L) // still inside the new window
        assertEquals("still writing", 2, store.saves.size)
        assertEquals("a second deadline was armed", 2, deadline.scheduled.size)
        deadline.fireAll()
        assertEquals(3, store.saves.size)
        assertTrue(store.saves.last().containsKey(id(3)))
    }

    @Test
    fun aSlowDeadlineWriteCannotLoseANewerSnapshot() {
        // Re-review 8490, the engine-level half: A (the deferred snapshot) is inside `store.save` while newer
        // frames arrive and a newer snapshot B is written. Nothing may be lost, and the newest snapshot must be
        // the one on disk at the end. The stale-generation rejection itself is proved deterministically in
        // SeenPersistWriteGuardTest (B-first, then A); this test covers the other interleaving, which a real
        // preemption can produce and which no unit test can order without hooks.
        var now = 1_797_000_000L
        val saves = Collections.synchronizedList(ArrayList<Map<Bytes8, Long>>())
        val deferredSaveStarted = CountDownLatch(1)
        val releaseDeferredSave = CountDownLatch(1)
        val store = object : SeenSetPersistence {
            override fun load(nowSec: Long): Map<Bytes8, Long> = emptyMap()
            override fun save(entries: Map<Bytes8, Long>) {
                val copy = LinkedHashMap(entries)
                // The first save is the immediate one (it happens on this thread); slow down the deferred one.
                if (saves.isNotEmpty() && deferredSaveStarted.count > 0L) {
                    deferredSaveStarted.countDown()
                    releaseDeferredSave.await(5, TimeUnit.SECONDS)
                }
                saves.add(copy)
            }
        }
        val deadline = FakeDeadline()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
            seenPersistDeadline = deadline,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L) // immediate write #1
        assertEquals(1, saves.size)
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L) // deferred, arms the deadline
        assertEquals(1, deadline.scheduled.size)

        val deadlineThread = Thread { deadline.fireNext() }
        deadlineThread.start()
        assertTrue("the deferred write must reach the store", deferredSaveStarted.await(5, TimeUnit.SECONDS))

        // While A sits inside the store, a newer frame arrives and arms a newer snapshot.
        now += 1
        engine.preseedSeen(listOf(id(3)), expiresAtSec = now + 600L)
        releaseDeferredSave.countDown()
        deadlineThread.join(5_000)
        assertFalse("the deadline thread must finish", deadlineThread.isAlive)
        deadline.fireAll() // B: the newest snapshot, written after A

        assertEquals(3, saves.size)
        assertTrue(
            "the newer snapshot must be on disk, not overwritten by the older one",
            saves.last().keys.containsAll(listOf(id(1), id(2), id(3))),
        )
        for (i in 1 until saves.size) {
            assertTrue(
                "snapshot $i must never be smaller than the one before it (a stale write won)",
                saves[i].keys.containsAll(saves[i - 1].keys),
            )
        }
    }

    @Test
    fun withNoDeadlineConfiguredTheWriteStaysDeferred() {
        // Historical behaviour, still used by the JVM-only durability tests: no scheduler, no timer.
        val now = 1_797_000_000L
        val store = CountingPersistence()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L)
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L)
        assertEquals(1, store.saves.size)
        assertFalse("no deadline fired, still dirty", store.saves.last().containsKey(id(2)))
        assertTrue(engine.flushSeenPersistence())
        assertTrue(store.saves.last().containsKey(id(2)))
    }
}
