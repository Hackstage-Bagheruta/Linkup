package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-06): the service's verified-announcement history has to stay bounded — a relayed
 * ALERT from a stranger appends the full body text, and nothing ever dropped it before.
 */
class BoundedAppendListTest {

    @Test
    fun keepsInsertionOrderUpToCapacity() {
        val list = BoundedAppendList<Int>(3)
        list.add(1)
        list.add(2)
        list.add(3)
        assertEquals(listOf(1, 2, 3), list.toList())
        assertEquals(3, list.size)
    }

    @Test
    fun oldestIsEvictedBeyondCapacity() {
        val evicted = ArrayList<Int>()
        val list = BoundedAppendList<Int>(3) { evicted.add(it) }
        (1..5).forEach { list.add(it) }
        assertEquals(listOf(3, 4, 5), list.toList())
        assertEquals(listOf(1, 2), evicted)
        assertEquals("memory must stay bounded", 3, list.size)
    }

    @Test
    fun evictionHookFiresForEveryOverflow() {
        // The service uses this to drop the matching "already read" id, so the two cannot disagree.
        val evicted = ArrayList<Int>()
        val list = BoundedAppendList<Int>(1) { evicted.add(it) }
        list.add(7)
        list.add(8)
        assertEquals(listOf(7), evicted)
        assertEquals(listOf(8), list.toList())
    }

    @Test
    fun iterationIsSafeWhileTheOwnerAppends() {
        val list = BoundedAppendList<Int>(2)
        list.add(1)
        list.add(2)
        var seen = 0
        for (item in list) {
            seen += 1
            // The service appends from the RX thread while the UI iterates under the same lock; the
            // iterator must not be invalidated by an eviction that happens mid-iteration.
            list.add(100 + item)
        }
        assertEquals(2, seen)
    }

    @Test(expected = IllegalArgumentException::class)
    fun capacityMustBePositive() {
        BoundedAppendList<Int>(0)
    }
}
