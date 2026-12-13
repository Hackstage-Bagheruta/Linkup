package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * BUGHUNT-2 (BH2-01): the 2 s LOC answer floor is written from the BLE worker thread and read/pruned
 * from the main thread on the 1 s tick. The old `HashMap` implementation threw
 * `ConcurrentModificationException` in that interleaving — on the main thread, i.e. a process kill.
 */
class PeerRequestTimestampsTest {

    private fun id(n: Int) = org.linkup.app.protocol.Bytes8(byteArrayOf(0, 0, 0, 0, 0, 0, 0, n.toByte()))

    @Test
    fun noteAndReadRoundTrip() {
        val map = PeerRequestTimestamps()
        map.note(id(1), 1_000L)
        assertEquals(1_000L, map.at(id(1)))
        assertEquals(null, map.at(id(2)))
    }

    @Test
    fun pruneDropsOnlyStaleEntries() {
        val map = PeerRequestTimestamps()
        map.note(id(1), 1_000L) // stale at now=1_100 with maxAge=50
        map.note(id(2), 1_090L) // fresh
        assertEquals(1, map.pruneOlderThan(nowSec = 1_100L, maxAgeSec = 50L))
        assertEquals(null, map.at(id(1)))
        assertEquals(1_090L, map.at(id(2)))
        assertEquals(1, map.size())
    }

    @Test
    fun forgetRemovesOnePeer() {
        val map = PeerRequestTimestamps()
        map.note(id(1), 5L)
        map.note(id(2), 5L)
        map.forget(id(1))
        assertEquals(null, map.at(id(1)))
        assertEquals(5L, map.at(id(2)))
    }

    /**
     * The regression test for the field crash: one thread keeps writing request times (received LOC
     * frames) while the tick thread prunes. With a plain `HashMap` this throws
     * `ConcurrentModificationException`; the concurrent backing map must not.
     */
    @Test
    fun concurrentWritesAndPruneNeverThrow() {
        val map = PeerRequestTimestamps()
        val threads = 4
        val pool = Executors.newFixedThreadPool(threads)
        val start = CountDownLatch(1)
        val failures = AtomicInteger(0)
        val iterations = 2_000
        val peers = (0..7).map { id(it) }

        repeat(threads - 1) { t ->
            pool.execute {
                start.await()
                try {
                    for (i in 0 until iterations) {
                        map.note(peers[(i + t) % peers.size], 1_000L + (i % 100))
                    }
                } catch (_: Throwable) {
                    failures.incrementAndGet()
                }
            }
        }
        pool.execute {
            start.await()
            try {
                for (i in 0 until iterations) {
                    map.pruneOlderThan(nowSec = 1_000L + i, maxAgeSec = 10L)
                    map.at(peers[i % peers.size])
                }
            } catch (_: Throwable) {
                failures.incrementAndGet()
            }
        }

        start.countDown()
        pool.shutdown()
        assertTrue("workers timed out", pool.awaitTermination(30, TimeUnit.SECONDS))
        assertEquals("concurrent access must never throw", 0, failures.get())
        assertFalse(map.size() > peers.size)
    }
}
