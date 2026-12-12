package org.linkup.app.protocol

/**
 * ORG-ANDROID (task `4971d189`): the offline retry queue for LOW-6 server sync.
 *
 * When the phone is online the app posts the REPORT/VOTE (and organizer RESOLVE) frames it
 * originates — and the ones it receives over BLE — to `/device/v1/reports` and `/device/v1/votes`
 * (`docs/spec/LOW-6.md` §6). Festival networks fail, so a frame must never be lost and must never
 * hammer the server: every queued frame carries an attempt counter and an earliest-next-attempt
 * time with **exponential backoff**.
 *
 * The queue is deterministic on purpose (no clock inside, the caller passes `nowSec`) so the
 * backoff schedule is exactly testable, and bounded so a long offline stretch cannot grow without
 * limit: when full, the oldest frame is dropped — the newest report still matters most.
 *
 * Items are keyed by the frame's **`msg_id`** (LOW-6 idempotency): re-queueing a frame that is
 * already pending just re-arms it, it never duplicates, and the transport also sends that same id
 * in `Idempotency-Key`, so a resend after a lost response cannot create a second report/vote.
 *
 * RAM object; the service persists [snapshot] so a restart does not drop a pending report.
 */
class RetryQueue(
    private val baseDelaySec: Long = DEFAULT_BASE_DELAY_SEC,
    private val maxDelaySec: Long = DEFAULT_MAX_DELAY_SEC,
    private val maxItems: Int = DEFAULT_MAX_ITEMS,
) {
    data class Item(
        /** LOW-6 frame `msg_id` (16 lowercase hex): the idempotency key of this upload. */
        val id: String,
        /** Exact signed BCAST frame, lowercase hex, as `POST /device/v1/{reports,votes}` expects. */
        val frameHex: String,
        val createdAtSec: Long,
        val attempts: Int = 0,
        val nextAttemptAtSec: Long = 0L,
    )

    private val items = ArrayList<Item>()

    val size: Int get() = items.size

    fun isEmpty(): Boolean = items.isEmpty()

    /** Queues (or re-arms) one frame. Returns false for a blank id or frame. */
    fun enqueue(id: String, frameHex: String, nowSec: Long): Boolean {
        if (id.isBlank() || frameHex.isBlank()) return false
        val existing = items.indexOfFirst { it.id == id }
        if (existing >= 0) {
            items[existing] = items[existing].copy(nextAttemptAtSec = nowSec)
            return true
        }
        if (items.size >= maxItems) items.removeAt(0)
        items.add(Item(id = id, frameHex = frameHex, createdAtSec = nowSec, nextAttemptAtSec = nowSec))
        return true
    }

    /** Frames that may be attempted at [nowSec], oldest first, at most [limit]. */
    fun due(nowSec: Long, limit: Int = DEFAULT_DUE_LIMIT): List<Item> =
        items.asSequence()
            .filter { nowSec >= it.nextAttemptAtSec }
            .sortedBy { it.createdAtSec }
            .take(limit.coerceAtLeast(0))
            .toList()

    /** Drops frames the server accepted (or definitively rejected). */
    fun onDone(ids: Collection<String>) {
        if (ids.isEmpty()) return
        val set = ids.toSet()
        items.removeAll { it.id in set }
    }

    /** Reschedules frames whose upload failed: `next = now + min(maxDelay, base * 2^(attempts-1))`. */
    fun onFailure(ids: Collection<String>, nowSec: Long) {
        if (ids.isEmpty()) return
        val set = ids.toSet()
        for (i in items.indices) {
            val item = items[i]
            if (item.id !in set) continue
            val attempts = item.attempts + 1
            items[i] = item.copy(attempts = attempts, nextAttemptAtSec = nowSec + backoffSec(attempts))
        }
    }

    /** Backoff for the given attempt count (1-based), capped at [maxDelaySec]. */
    fun backoffSec(attempts: Int): Long {
        if (attempts <= 1) return baseDelaySec
        var delay = baseDelaySec
        repeat(attempts - 1) {
            delay *= 2
            if (delay >= maxDelaySec) return maxDelaySec
        }
        return delay.coerceAtMost(maxDelaySec)
    }

    fun contains(id: String): Boolean = items.any { it.id == id }

    /** Copy for persistence (the service serializes it next to the other RAM-adjacent state). */
    fun snapshot(): List<Item> = items.toList()

    /** Restores a persisted snapshot; blank entries are ignored, the newest [maxItems] are kept. */
    fun restore(saved: List<Item>) {
        items.clear()
        saved.filter { it.id.isNotBlank() && it.frameHex.isNotBlank() }
            .takeLast(maxItems)
            .forEach { items.add(it) }
    }

    fun clear() {
        items.clear()
    }

    companion object {
        const val DEFAULT_BASE_DELAY_SEC = 30L
        const val DEFAULT_MAX_DELAY_SEC = 900L
        const val DEFAULT_MAX_ITEMS = 50

        /** One frame per tick: LOW-6 posts are small, but a congested cell should not be flooded. */
        const val DEFAULT_DUE_LIMIT = 1
    }
}
