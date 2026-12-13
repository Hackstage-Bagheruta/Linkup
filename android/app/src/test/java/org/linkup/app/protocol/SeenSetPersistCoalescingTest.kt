package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-07): `onReceiveRaw` used to rewrite the whole persisted dedup set on every accepted
 * msg_id, **inside** the engine monitor that the BLE client also needs on its handler thread. Under
 * crowd traffic that is a full temp-file write per frame in the one place the app cannot stall.
 *
 * The interval is opt-in (`0` keeps the historical write-per-insert behaviour the durability tests
 * pin), so this test drives the non-zero configuration the Android service uses. The clock is in
 * whole seconds, which is exactly the granularity that matters in the field: the frames that hurt are
 * the ones arriving several per second.
 */
class SeenSetPersistCoalescingTest {

    private class CountingPersistence : SeenSetPersistence {
        val saves = ArrayList<Map<Bytes8, Long>>()
        override fun load(nowSec: Long): Map<Bytes8, Long> = emptyMap()
        override fun save(entries: Map<Bytes8, Long>) {
            saves.add(LinkedHashMap(entries))
        }
    }

    /** A valid own id: RelayEngine rejects the all-zero user_id. */
    private fun id(n: Int) = Bytes8(byteArrayOf(9, 0, 0, 0, 0, 0, 0, n.toByte()))

    @Test
    fun burstWithinOneSecondCostsOneWriteAndKeepsTheState() {
        var now = 1_797_000_000L
        val store = CountingPersistence()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
        )

        // 20 frames inside one second: a busy relay minute looks like this, repeated.
        for (i in 1..20) {
            engine.preseedSeen(listOf(id(i)), expiresAtSec = now + 600L)
        }
        assertEquals("a frame burst must not rewrite the file per frame", 1, store.saves.size)
        assertTrue("the in-memory set still saw every frame", engine.isSeen(id(20), now))
        assertFalse("frames after the first are deferred", store.saves.last().containsKey(id(20)))

        // The service flushes on stop/destroy: the deferred entries must land on disk then.
        assertTrue(engine.flushSeenPersistence())
        assertEquals(2, store.saves.size)
        assertTrue("flush must persist the whole set", store.saves.last().containsKey(id(20)))
        assertFalse("nothing left to flush", engine.flushSeenPersistence())
    }

    @Test
    fun writesResumeAfterTheIntervalElapses() {
        var now = 1_797_000_000L
        val store = CountingPersistence()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
            seenPersistMinIntervalSec = 2L,
        )
        engine.preseedSeen(listOf(id(1)), expiresAtSec = now + 600L) // immediate (first write)
        engine.preseedSeen(listOf(id(2)), expiresAtSec = now + 600L) // deferred
        assertEquals(1, store.saves.size)

        now += 2 // past the 2 s window: the next insert writes again
        engine.preseedSeen(listOf(id(3)), expiresAtSec = now + 600L)
        assertEquals(2, store.saves.size)
        assertTrue(store.saves.last().keys.containsAll(listOf(id(1), id(2), id(3))))
    }

    @Test
    fun zeroIntervalKeepsWritingEveryFrame() {
        var now = 1_797_000_000L
        val store = CountingPersistence()
        val engine = RelayEngine(
            ownUserId = id(1),
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            seenPersistence = store,
        )
        repeat(3) { i ->
            now += 1
            engine.preseedSeen(listOf(id(i + 1)), expiresAtSec = now + 600L)
        }
        assertEquals("default stays durability-first for the restart tests", 3, store.saves.size)
        assertFalse(engine.flushSeenPersistence())
    }
}
