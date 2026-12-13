package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * ORG-ANDROID (task `4971d189`): the **offline outbox** for LOW-6 §6 frame sync.
 *
 * When the phone is online it posts the REPORT/VOTE/RESOLVE frames it originates — and the ones it
 * receives over BLE — to `POST /device/v1/frames` (`docs/ops/ORGANIZER-PLATFORM.md` §5.1). Festival
 * networks fail, so a frame must never be lost and must never hammer the server: every queued frame
 * carries an attempt counter and an earliest-next-attempt time with **exponential backoff**
 * (`min(900, 30 · 2^(n−1))`, the platform's pinned schedule, §11 "Degraded modes").
 *
 * Three properties this class guarantees, and the tests pin:
 *
 * 1. **Bounded** — at most [maxItems] frames; when full the *oldest* is dropped, because the newest
 *    report is the one the organizers still need.
 * 2. **Idempotent** — items are keyed by the frame's `msg_id`, so re-queueing a pending frame only
 *    re-arms it, and a resend after a lost response cannot create a second report or vote.
 * 3. **Restart-safe** — every mutation is written through [persistence], so process death (which
 *    Android does to a background service at will) loses nothing. The clock is **injected**, so the
 *    backoff schedule is exactly testable and a wall-clock jump cannot silently flush the queue.
 * 4. **Never on the caller's thread** — when [saveDispatcher] is set, the document write is handed to
 *    that executor, so enqueueing a frame from the relay listener or a UI tap never performs disk
 *    I/O on the BLE/UI thread (review N5). Writes stay ordered because the service gives it a
 *    single-threaded executor.
 *
 * It never touches BLE, never blocks, and never throws: the transport runs on a worker thread and
 * a broken persistence file degrades to an empty queue instead of crashing the service.
 */
class OrgOutbox(
    private val baseDelaySec: Long = DEFAULT_BASE_DELAY_SEC,
    private val maxDelaySec: Long = DEFAULT_MAX_DELAY_SEC,
    private val maxItems: Int = DEFAULT_MAX_ITEMS,
    private val persistence: OrgOutboxPersistence? = null,
    /**
     * Review N5: where a mutation is written to [persistence]. `null` (tests, and any caller already
     * off the UI thread) writes inline; the service passes its single worker executor so a JSON
     * write **never** happens on the BLE or UI thread. The snapshot is taken under the queue lock,
     * so a later mutation cannot be lost by an out-of-order write.
     */
    private val saveDispatcher: (((() -> Unit) -> Unit))? = null,
) {
    data class Item(
        /** LOW-6 frame `msg_id` (16 lowercase hex): the idempotency key of this upload. */
        val id: String,
        /** Exact signed BCAST frame, lowercase hex, as `POST /device/v1/frames` expects. */
        val frameHex: String,
        val createdAtSec: Long,
        val attempts: Int = 0,
        val nextAttemptAtSec: Long = 0L,
    )

    private val items = ArrayList<Item>()

    init {
        restore(persistence?.load().orEmpty())
    }

    val size: Int get() = items.size

    fun isEmpty(): Boolean = items.isEmpty()

    fun items(): List<Item> = items.toList()

    /** Queues (or re-arms) one frame. Returns false for a blank id or frame. */
    @Synchronized
    fun enqueue(id: String, frameHex: String, nowSec: Long): Boolean {
        if (id.isBlank() || frameHex.isBlank()) return false
        val existing = items.indexOfFirst { it.id == id }
        if (existing >= 0) {
            items[existing] = items[existing].copy(nextAttemptAtSec = nowSec)
            persistLocked()
            return true
        }
        if (items.size >= maxItems) items.removeAt(0)
        items.add(Item(id = id, frameHex = frameHex, createdAtSec = nowSec, nextAttemptAtSec = nowSec))
        persistLocked()
        return true
    }

    /** Frames that may be attempted at [nowSec], oldest first, at most [limit]. */
    @Synchronized
    fun due(nowSec: Long, limit: Int = DEFAULT_DUE_LIMIT): List<Item> =
        items.asSequence()
            .filter { nowSec >= it.nextAttemptAtSec }
            .sortedBy { it.createdAtSec }
            .take(limit.coerceAtLeast(0))
            .toList()

    /** Drops frames the server accepted (or definitively rejected). */
    @Synchronized
    fun onDone(ids: Collection<String>) {
        if (ids.isEmpty()) return
        val set = ids.toSet()
        if (items.removeAll { it.id in set }) persistLocked()
    }

    /** Reschedules frames whose upload failed: `next = now + min(maxDelay, base * 2^(attempts-1))`. */
    @Synchronized
    fun onFailure(ids: Collection<String>, nowSec: Long) {
        if (ids.isEmpty()) return
        val set = ids.toSet()
        var changed = false
        for (i in items.indices) {
            val item = items[i]
            if (item.id !in set) continue
            val attempts = item.attempts + 1
            items[i] = item.copy(attempts = attempts, nextAttemptAtSec = nowSec + backoffSec(attempts))
            changed = true
        }
        if (changed) persistLocked()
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

    @Synchronized
    fun contains(id: String): Boolean = items.any { it.id == id }

    /** Copy for the caller's own bookkeeping (the queue itself is already persisted). */
    @Synchronized
    fun snapshot(): List<Item> = items.toList()

    /** Restores a snapshot (a restart, or a restored persistence document). */
    @Synchronized
    fun restore(saved: List<Item>) {
        items.clear()
        saved.filter { it.id.isNotBlank() && it.frameHex.isNotBlank() }
            .takeLast(maxItems)
            .forEach { items.add(it) }
    }

    @Synchronized
    fun clear() {
        items.clear()
        persistLocked()
    }

    /**
     * Writes the current queue. Called with the queue lock held, so the snapshot is consistent; the
     * actual I/O goes wherever [saveDispatcher] sends it (the worker thread in production).
     */
    private fun persistLocked() {
        val target = persistence ?: return
        val snapshot = items.toList()
        val write = { runCatching { target.save(snapshot) }; Unit }
        val dispatch = saveDispatcher
        if (dispatch == null) {
            write()
        } else {
            runCatching { dispatch(write) }
        }
    }

    companion object {
        /** Platform-pinned backoff start (§11): 30 s. */
        const val DEFAULT_BASE_DELAY_SEC = 30L

        /** Platform-pinned backoff ceiling (§11): 900 s. */
        const val DEFAULT_MAX_DELAY_SEC = 900L

        /** Platform-pinned queue bound (§11): <= 50 items. */
        const val DEFAULT_MAX_ITEMS = 50

        /** One frame per tick: LOW-6 posts are small, but a congested cell should not be flooded. */
        const val DEFAULT_DUE_LIMIT = 1
    }
}

/**
 * Restart-safety hook of [OrgOutbox]. Implemented over a file in `filesDir` in production
 * ([FileOrgOutboxPersistence]) and by an in-memory map in the unit tests, so the restart path is
 * exercised without touching the Android file system.
 */
interface OrgOutboxPersistence {
    fun load(): List<OrgOutbox.Item>
    fun save(items: List<OrgOutbox.Item>)
}

/**
 * JSON document in `filesDir`, written through a temp file + rename so a kill mid-write cannot
 * leave a truncated queue behind (same discipline as the imported organizer keys).
 */
class FileOrgOutboxPersistence(private val file: File) : OrgOutboxPersistence {

    override fun load(): List<OrgOutbox.Item> {
        if (!file.exists()) return emptyList()
        return runCatching {
            val arr = JSONArray(file.readText(Charsets.UTF_8))
            val out = ArrayList<OrgOutbox.Item>(arr.length())
            for (i in 0 until arr.length()) {
                val obj = arr.optJSONObject(i) ?: continue
                val id = obj.optString("id", "")
                val frameHex = obj.optString("frame_hex", "")
                if (id.isBlank() || frameHex.isBlank()) continue
                out.add(
                    OrgOutbox.Item(
                        id = id,
                        frameHex = frameHex,
                        createdAtSec = obj.optLong("created_at", 0L),
                        attempts = obj.optInt("attempts", 0).coerceAtLeast(0),
                        nextAttemptAtSec = obj.optLong("next_attempt_at", 0L),
                    )
                )
            }
            out
        }.getOrDefault(emptyList())
    }

    override fun save(items: List<OrgOutbox.Item>) {
        runCatching {
            file.parentFile?.mkdirs()
            val arr = JSONArray()
            for (item in items) {
                arr.put(
                    JSONObject()
                        .put("id", item.id)
                        .put("frame_hex", item.frameHex)
                        .put("created_at", item.createdAtSec)
                        .put("attempts", item.attempts)
                        .put("next_attempt_at", item.nextAttemptAtSec)
                )
            }
            val text = arr.toString()
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(text, Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                file.writeText(text, Charsets.UTF_8)
                tmp.delete()
            }
        }
    }
}
