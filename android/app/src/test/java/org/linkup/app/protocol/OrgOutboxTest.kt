package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): the offline outbox state machine, including **process death**.
 *
 * The platform pins the schedule (`docs/ops/ORGANIZER-PLATFORM.md` §11 "Degraded modes"): bounded at
 * 50 items, exponential backoff `min(900, 30·2^(n−1))`. Android kills background services at will,
 * so the queue is written through a persistence document on every mutation and the restart path is
 * tested with the same document, not with a RAM snapshot.
 */
class OrgOutboxTest {

    /** Stand-in for `org/outbox_v1.json`: same load/save contract, no file system. */
    private class FakePersistence : OrgOutboxPersistence {
        var stored: List<OrgOutbox.Item> = emptyList()
        var saves = 0
        override fun load(): List<OrgOutbox.Item> = stored
        override fun save(items: List<OrgOutbox.Item>) {
            stored = items.toList()
            saves++
        }
    }

    @Test
    fun enqueueIsIdempotentByFrameMsgId() {
        val outbox = OrgOutbox()
        assertTrue(outbox.enqueue("0011223344556677", "aa", nowSec = 100L))
        assertTrue(outbox.enqueue("0011223344556677", "aa", nowSec = 200L))
        assertEquals(1, outbox.size)
        // Re-queueing re-arms it for "now" instead of duplicating the upload.
        assertEquals(200L, outbox.due(200L).single().nextAttemptAtSec)
        assertFalse(outbox.enqueue("", "aa", nowSec = 200L))
        assertFalse(outbox.enqueue("0011223344556677", "", nowSec = 200L))
    }

    @Test
    fun dueReturnsOldestFirstAndRespectsTheLimit() {
        val outbox = OrgOutbox()
        outbox.enqueue("aaaaaaaaaaaaaaaa", "aa", nowSec = 300L)
        outbox.enqueue("bbbbbbbbbbbbbbbb", "bb", nowSec = 100L)
        outbox.enqueue("cccccccccccccccc", "cc", nowSec = 200L)
        assertEquals(listOf("bbbbbbbbbbbbbbbb", "cccccccccccccccc", "aaaaaaaaaaaaaaaa"),
            outbox.due(300L, limit = 3).map { it.id })
        assertEquals(1, outbox.due(300L).size) // DEFAULT_DUE_LIMIT = 1: one frame per tick
        assertEquals(0, outbox.due(300L, limit = 0).size)
    }

    @Test
    fun failureBacksOffExponentiallyTo900s() {
        val outbox = OrgOutbox()
        outbox.enqueue("aaaaaaaaaaaaaaaa", "aa", nowSec = 0L)
        assertEquals(30L, outbox.backoffSec(1))
        assertEquals(60L, outbox.backoffSec(2))
        assertEquals(120L, outbox.backoffSec(3))
        assertEquals(240L, outbox.backoffSec(4))
        assertEquals(480L, outbox.backoffSec(5))
        assertEquals(900L, outbox.backoffSec(6))
        assertEquals(900L, outbox.backoffSec(50))

        outbox.onFailure(listOf("aaaaaaaaaaaaaaaa"), nowSec = 1_000L)
        assertEquals(1, outbox.size)
        val item = outbox.snapshot().single()
        assertEquals(1, item.attempts)
        assertEquals(1_030L, item.nextAttemptAtSec)
        assertTrue(outbox.due(1_029L).isEmpty())
        assertEquals(1, outbox.due(1_030L).size)

        // Second failure: 60 s, i.e. min(900, 30 · 2^(n−1)).
        outbox.onFailure(listOf("aaaaaaaaaaaaaaaa"), nowSec = 1_030L)
        assertEquals(2, outbox.snapshot().single().attempts)
        assertEquals(1_090L, outbox.snapshot().single().nextAttemptAtSec)
    }

    @Test
    fun doneDropsTheFrameAndTheQueueIsBounded() {
        val outbox = OrgOutbox(maxItems = 3)
        for (i in 0 until 5) {
            outbox.enqueue("id$i", "frame$i", nowSec = i.toLong())
        }
        // Bounded: the oldest three are dropped, the newest three are kept.
        assertEquals(3, outbox.size)
        assertEquals(listOf("id2", "id3", "id4"), outbox.snapshot().map { it.id })

        outbox.onDone(listOf("id3"))
        assertEquals(listOf("id2", "id4"), outbox.snapshot().map { it.id })
        outbox.onDone(emptyList())
        assertEquals(2, outbox.size)
    }

    /** The restart: a fresh outbox over the same document keeps attempts and the backoff deadline. */
    @Test
    fun queueSurvivesProcessDeath() {
        val persistence = FakePersistence()
        val first = OrgOutbox(persistence = persistence)
        first.enqueue("0011223344556677", "deadbeef", nowSec = 500L)
        first.onFailure(listOf("0011223344556677"), nowSec = 500L)
        assertTrue(persistence.saves >= 2)

        // Process death + restart.
        val second = OrgOutbox(persistence = persistence)
        assertEquals(1, second.size)
        val restored = second.snapshot().single()
        assertEquals("0011223344556677", restored.id)
        assertEquals("deadbeef", restored.frameHex)
        assertEquals(500L, restored.createdAtSec)
        assertEquals(1, restored.attempts)
        assertEquals(530L, restored.nextAttemptAtSec)
        assertTrue(second.due(529L).isEmpty())
        assertEquals(1, second.due(530L).size)
    }

    @Test
    fun restoreIgnoresBlankEntriesAndKeepsTheNewest() {
        val outbox = OrgOutbox(maxItems = 2)
        outbox.restore(
            listOf(
                OrgOutbox.Item("", "aa", 0L),
                OrgOutbox.Item("a", "", 0L),
                OrgOutbox.Item("keep1", "aa", 1L),
                OrgOutbox.Item("keep2", "bb", 2L),
                OrgOutbox.Item("keep3", "cc", 3L),
            )
        )
        assertEquals(listOf("keep2", "keep3"), outbox.snapshot().map { it.id })
    }

    /**
     * Review N5: the document write is handed to the injected dispatcher, so the thread that
     * enqueues a frame (relay listener / UI tap) never performs disk I/O. Ordering is preserved
     * because the service gives the outbox a single-threaded executor.
     */
    @Test
    fun documentWritesAreDispatchedOffTheCallerThread() {
        val persistence = FakePersistence()
        val queued = ArrayList<() -> Unit>()
        val outbox = OrgOutbox(
            persistence = persistence,
            saveDispatcher = { write -> queued.add(write) },
        )

        outbox.enqueue("0011223344556677", "aa", nowSec = 100L)
        assertEquals("nothing written on the caller thread", 0, persistence.saves)
        assertEquals(1, queued.size)
        // The in-memory queue is already updated (the lock is released before the I/O).
        assertEquals(1, outbox.size)

        outbox.onFailure(listOf("0011223344556677"), nowSec = 100L)
        assertEquals(0, persistence.saves)
        assertEquals(2, queued.size)

        // Drain like the worker thread would.
        queued.forEach { it() }
        assertEquals(2, persistence.saves)
        assertEquals(1, persistence.stored.size)
        assertEquals(1, persistence.stored.single().attempts)
        assertEquals(130L, persistence.stored.single().nextAttemptAtSec)
    }

    /** A dispatcher that refuses the task must not lose the in-memory queue or throw. */
    @Test
    fun refusingDispatcherKeepsTheQueueUsable() {
        val outbox = OrgOutbox(
            persistence = FakePersistence(),
            saveDispatcher = { throw java.util.concurrent.RejectedExecutionException("shutdown") },
        )
        assertTrue(outbox.enqueue("0011223344556677", "aa", nowSec = 1L))
        assertEquals(1, outbox.size)
    }

    /** A corrupt document degrades to an empty queue instead of crashing the service. */
    @Test
    fun corruptPersistenceDegradesToEmptyQueue() {
        val file = java.io.File.createTempFile("outbox", ".json")
        try {
            file.writeText("{not json", Charsets.UTF_8)
            val outbox = OrgOutbox(persistence = FileOrgOutboxPersistence(file))
            assertTrue(outbox.isEmpty())
            outbox.enqueue("0011223344556677", "aa", nowSec = 1L)
            // …and the round trip through the real file writer works.
            val reloaded = OrgOutbox(persistence = FileOrgOutboxPersistence(file))
            assertEquals(1, reloaded.size)
            assertEquals("0011223344556677", reloaded.snapshot().single().id)
        } finally {
            file.delete()
        }
    }
}
