package org.linkup.app.protocol

import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-07, re-review 8490): the ordered writer that stops a stale snapshot from overwriting a newer
 * one.
 *
 * The defect: since BH2-07 the deferred flush and `flushSeenPersistence` snapshot under the engine monitor and
 * write **outside** it. The monitor used to be what ordered those writes; without a replacement, thread A can
 * snapshot at t1, be descheduled, and reach the store after thread B snapshotted at t2 > t1 and already wrote —
 * A then overwrites B, and B's frames are gone for good (`seenPersistDirty` is already false).
 *
 * These tests are the latch experiment the review asked for, at the unit that decides it: B lands first, A
 * arrives afterwards and must be rejected.
 */
class SeenPersistWriteGuardTest {

    @Test
    fun aStaleSnapshotArrivingAfterANewerOneIsRejected() {
        val guard = SeenPersistWriteGuard()
        val written = ArrayList<String>()

        // B: the newer snapshot (generation 2) lands first.
        assertTrue(guard.write(2) { written.add("B") })
        // A: the older snapshot (generation 1) arrives afterwards, which is exactly the race.
        assertFalse("a stale snapshot must not overwrite a newer one", guard.write(1) { written.add("A") })

        assertEquals(listOf("B"), written)
    }

    @Test
    fun aNewerSnapshotAlwaysWinsHoweverTheThreadsInterleave() {
        val guard = SeenPersistWriteGuard()
        val written = ArrayList<String>()
        assertTrue(guard.write(3) { written.add("newest") })
        assertFalse(guard.write(2) { written.add("older") })
        assertFalse(guard.write(1) { written.add("oldest") })
        assertEquals(listOf("newest"), written)
    }

    @Test
    fun writesAreSerializedSoAnEnteredWriteCannotBeInterleaved() {
        val guard = SeenPersistWriteGuard()
        val written = Collections.synchronizedList(ArrayList<String>())
        val aInside = CountDownLatch(1)
        val releaseA = CountDownLatch(1)
        val bArrived = CountDownLatch(1)

        val a = Thread {
            guard.write(1) {
                aInside.countDown()
                releaseA.await(5, TimeUnit.SECONDS)
                written.add("A")
            }
        }
        a.start()
        assertTrue("A must be inside the writer", aInside.await(5, TimeUnit.SECONDS))

        val bResult = java.util.concurrent.atomic.AtomicBoolean(false)
        val b = Thread {
            bArrived.countDown()
            bResult.set(guard.write(2) { written.add("B") })
        }
        b.start()
        assertTrue(bArrived.await(5, TimeUnit.SECONDS))

        // B is at (or inside) the writer, and nothing has been written yet: the writer is held by A.
        assertTrue("nothing may be written while A holds the writer", written.isEmpty())

        releaseA.countDown()
        a.join(5_000)
        b.join(5_000)
        assertFalse(a.isAlive)
        assertFalse(b.isAlive)
        assertEquals("one writer, in generation order, newest last", listOf("A", "B"), written)
        assertTrue("B's generation is newer, so it must be accepted", bResult.get())
    }

    @Test
    fun rewritingTheSameGenerationIsAllowed() {
        // The immediate path and a deadline that fired for the same state can legitimately carry the same
        // generation; re-writing it is harmless, whereas rejecting it would silently drop a legitimate write.
        val guard = SeenPersistWriteGuard()
        val written = ArrayList<String>()
        assertTrue(guard.write(7) { written.add("first") })
        assertTrue(guard.write(7) { written.add("same generation") })
        assertEquals(listOf("first", "same generation"), written)
    }
}
