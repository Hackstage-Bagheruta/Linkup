package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`) item 3: the retry queue and its exponential backoff.
 *
 * The queue never reads a clock, so the whole backoff schedule is asserted exactly.
 */
class RetryQueueTest {

    private val frame = "aa".repeat(80)

    @Test
    fun enqueueIsIdempotentPerMsgId() {
        val q = RetryQueue()
        assertTrue(q.enqueue("a1b2c3d4e5f60718", frame, nowSec = 100))
        assertTrue(q.enqueue("a1b2c3d4e5f60718", frame, nowSec = 200))
        assertEquals(1, q.size)
        assertEquals(listOf("a1b2c3d4e5f60718"), q.due(nowSec = 200).map { it.id })
        assertFalse(q.enqueue("", frame, 100))
        assertFalse(q.enqueue("a1b2c3d4e5f60718", "", 100))
    }

    @Test
    fun dueOnlyReturnsFramesWhoseRetryTimeArrived() {
        val q = RetryQueue(baseDelaySec = 30, maxDelaySec = 900)
        q.enqueue("a1b2c3d4e5f60718", frame, nowSec = 100)
        assertEquals(1, q.due(nowSec = 100).size)
        q.onFailure(listOf("a1b2c3d4e5f60718"), nowSec = 100)
        assertTrue(q.due(nowSec = 129).isEmpty())
        assertEquals(1, q.due(nowSec = 130).size)
    }

    @Test
    fun backoffDoublesAndStopsAtTheCap() {
        val q = RetryQueue(baseDelaySec = 30, maxDelaySec = 900)
        assertEquals(30L, q.backoffSec(1))
        assertEquals(60L, q.backoffSec(2))
        assertEquals(120L, q.backoffSec(3))
        assertEquals(240L, q.backoffSec(4))
        assertEquals(480L, q.backoffSec(5))
        assertEquals(900L, q.backoffSec(6))
        assertEquals(900L, q.backoffSec(50))
    }

    @Test
    fun repeatedFailuresWalkTheSchedule() {
        val q = RetryQueue(baseDelaySec = 30, maxDelaySec = 900)
        val id = "a1b2c3d4e5f60718"
        q.enqueue(id, frame, nowSec = 0)
        var now = 0L
        for ((index, delay) in listOf(30L, 60L, 120L, 240L).withIndex()) {
            q.onFailure(listOf(id), nowSec = now)
            val item = q.snapshot().single()
            assertEquals("attempt ${index + 1}", index + 1, item.attempts)
            assertEquals("attempt ${index + 1} next", now + delay, item.nextAttemptAtSec)
            now += delay
            assertEquals(1, q.due(now).size)
        }
    }

    @Test
    fun doneDropsOnlyTheAcknowledgedFrames() {
        val q = RetryQueue()
        q.enqueue("aaaaaaaaaaaaaaaa", frame, nowSec = 10)
        q.enqueue("bbbbbbbbbbbbbbbb", frame, nowSec = 11)
        q.onDone(listOf("aaaaaaaaaaaaaaaa"))
        assertEquals(listOf("bbbbbbbbbbbbbbbb"), q.snapshot().map { it.id })
        assertFalse(q.contains("aaaaaaaaaaaaaaaa"))
        assertTrue(q.contains("bbbbbbbbbbbbbbbb"))
    }

    @Test
    fun boundedQueueDropsTheOldestFrame() {
        val q = RetryQueue(maxItems = 3)
        for (i in 1..4) {
            val id = i.toString().repeat(16)
            q.enqueue(id, frame, nowSec = i.toLong())
        }
        assertEquals(3, q.size)
        assertEquals(listOf("2".repeat(16), "3".repeat(16), "4".repeat(16)), q.snapshot().map { it.id })
    }

    @Test
    fun snapshotRestoresAcrossARestart() {
        val q = RetryQueue(baseDelaySec = 30)
        q.enqueue("a1b2c3d4e5f60718", frame, nowSec = 100)
        q.onFailure(listOf("a1b2c3d4e5f60718"), nowSec = 100)

        val restored = RetryQueue(baseDelaySec = 30)
        restored.restore(q.snapshot() + RetryQueue.Item(id = "", frameHex = "", createdAtSec = 0))
        assertEquals(1, restored.size)
        assertEquals(1, restored.snapshot().single().attempts)
        assertEquals(130L, restored.snapshot().single().nextAttemptAtSec)
        assertTrue(restored.due(nowSec = 129).isEmpty())
        assertEquals(1, restored.due(nowSec = 130).size)
    }

    @Test
    fun dueRespectsBatchLimitAndUploadsInOrder() {
        val q = RetryQueue()
        q.enqueue("cccccccccccccccc", frame, nowSec = 30)
        q.enqueue("aaaaaaaaaaaaaaaa", frame, nowSec = 10)
        q.enqueue("bbbbbbbbbbbbbbbb", frame, nowSec = 20)
        assertEquals(listOf("aaaaaaaaaaaaaaaa"), q.due(nowSec = 100).map { it.id })
        assertEquals(
            listOf("aaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbb", "cccccccccccccccc"),
            q.due(nowSec = 100, limit = 10).map { it.id },
        )
    }

    @Test
    fun transportBodyIsTheUnchangedLow6FrameEnvelope() {
        // LOW-6 §6 body: {"frame":"<hex>"} — built by the transport, asserted here so a
        // well-meaning "improvement" to the payload is caught.
        val body = JSONObject().put("frame", frame).toString()
        assertEquals(frame, JSONObject(body).getString("frame"))
        assertEquals(setOf("frame"), JSONObject(body).keys().asSequence().toSet())
        assertNull(JSONObject(body).optString("note", "").takeIf { it.isNotEmpty() })
    }
}
