package org.linkup.app.deviceapi

import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.min

/**
 * DEVICE-API (LOW-6 §6): the offline-first frame queue.
 *
 * A report is captured on a phone that is usually NOT online, and the server is only a copy. So the
 * rule this class implements is: **a captured frame is on disk before it is ever sent, and it leaves
 * the queue only when the server has answered about it** (accepted, or refused for these exact bytes).
 * Losing a report because the network flapped is the failure this file exists to prevent.
 *
 * Design points that matter:
 *
 *  - **One tiny file per frame** ([DirPendingFrameStore]). Enqueue is a single small write of a single
 *    small file, not a rewrite of the whole queue, so the BLE thread that just captured a report is
 *    never held up by I/O proportional to the backlog. Removal is one delete. The directory IS the
 *    durable state, so a process kill between "captured" and "synced" loses nothing.
 *  - **Never blocks the transport.** [drain] does the network work; callers run it on a background
 *    executor. [enqueue] takes one short lock that covers the in-memory index plus a single small file
 *    write (one frame, a few hundred bytes), so capturing a report costs no more than that.
 *  - **Bounded.** [maxPending] caps the backlog (a phone that was offline for a whole festival must not
 *    grow a database); the oldest entries are dropped first, and every drop is counted.
 *  - **Deterministic backoff.** A retryable failure schedules the frame at `now + backoff(attempts)`
 *    instead of hammering a dead server, and a terminal refusal is dropped instead of being retried
 *    forever (the server already said no to those exact bytes).
 *  - **Idempotent by `msg_id`.** The server accepts a re-posted REPORT as `{accepted, duplicate}` and the
 *    queue dedups on the same 16-byte id, so a frame can be posted twice without creating two reports.
 */

/** One queued frame: the LOW-6 signed BCAST, its `msg_id`, and its retry bookkeeping. */
data class PendingReportFrame(
    /** 16-byte `msg_id` hex, lowercase — also the server's `reports.id`. */
    val msgIdHex: String,
    /** Lowercase hex of the exact signed frame (the same bytes that went over BLE). */
    val frameHex: String,
    val enqueuedAtSec: Long,
    val attempts: Int = 0,
    val nextAttemptAtSec: Long = 0L,
)

/** Where the queue's durable state lives. Implementations must be crash-safe per entry. */
interface PendingFrameStore {
    fun load(): List<PendingReportFrame>
    fun upsert(entry: PendingReportFrame)
    fun remove(msgIdHex: String)
    fun clear()
}

/**
 * Durable store: one file per frame in [dir], written to a `.tmp` then renamed, so a reader never sees a
 * half-written entry. The format is line-oriented `key=value` and deliberately boring: it must be
 * readable after an app update, and there is nothing to migrate when a key is added.
 */
class DirPendingFrameStore(private val dir: File) : PendingFrameStore {

    override fun load(): List<PendingReportFrame> {
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(SUFFIX) } ?: return emptyList()
        val out = ArrayList<PendingReportFrame>(files.size)
        for (f in files) {
            val entry = runCatching { decode(f.readText(Charsets.UTF_8)) }.getOrNull()
            // A file we cannot parse is dropped from the index but NOT deleted here: load() must not have
            // side effects on the durable state (it may run on a different thread than the writer).
            if (entry != null) out.add(entry)
        }
        out.sortBy { it.enqueuedAtSec }
        return out
    }

    override fun upsert(entry: PendingReportFrame) {
        dir.mkdirs()
        val target = File(dir, entry.msgIdHex + SUFFIX)
        val tmp = File(dir, entry.msgIdHex + TMP_SUFFIX)
        val text = buildString {
            appendLine("msg_id=${entry.msgIdHex}")
            appendLine("frame=${entry.frameHex}")
            appendLine("enqueued_at=${entry.enqueuedAtSec}")
            appendLine("attempts=${entry.attempts}")
            appendLine("next_attempt_at=${entry.nextAttemptAtSec}")
        }
        tmp.writeText(text, Charsets.UTF_8)
        if (!tmp.renameTo(target)) {
            // rename is atomic on the same filesystem; if it ever fails, fall back to a direct write so
            // the frame is still durable rather than living only in RAM.
            target.writeText(text, Charsets.UTF_8)
            tmp.delete()
        }
    }

    override fun remove(msgIdHex: String) {
        File(dir, msgIdHex + SUFFIX).delete()
        File(dir, msgIdHex + TMP_SUFFIX).delete()
    }

    override fun clear() {
        dir.listFiles()?.forEach { it.delete() }
    }

    private fun decode(text: String): PendingReportFrame? {
        val map = HashMap<String, String>(8)
        for (line in text.lineSequence()) {
            val idx = line.indexOf('=')
            if (idx <= 0) continue
            map[line.substring(0, idx)] = line.substring(idx + 1)
        }
        val msgId = map["msg_id"] ?: return null
        val frame = map["frame"] ?: return null
        if (msgId.length != MSG_ID_HEX_LEN) return null
        if (frame.isEmpty() || frame.length % 2 != 0) return null
        return PendingReportFrame(
            msgIdHex = msgId,
            frameHex = frame,
            enqueuedAtSec = map["enqueued_at"]?.toLongOrNull() ?: 0L,
            attempts = map["attempts"]?.toIntOrNull() ?: 0,
            nextAttemptAtSec = map["next_attempt_at"]?.toLongOrNull() ?: 0L,
        )
    }

    companion object {
        const val SUFFIX = ".frame"
        const val TMP_SUFFIX = ".frame.tmp"
        const val MSG_ID_HEX_LEN = 16
    }
}

/** Result of one [ReportSyncQueue.drain] pass; every field is a count, so a caller does no arithmetic. */
data class DrainResult(
    val attempted: Int = 0,
    val accepted: Int = 0,
    val rejected: Int = 0,
    val retryScheduled: Int = 0,
    /** True when the pass stopped early because the install is not enrolled (no loop, no spam). */
    val stoppedUnauthorized: Boolean = false,
)

/**
 * The queue. Thread-safe; no Android types, no network types — [drain] takes the client as a parameter so
 * the whole thing is testable off-device and so the service keeps one place where I/O happens.
 */
class ReportSyncQueue(
    private val store: PendingFrameStore,
    private val maxPending: Int = MAX_PENDING,
    private val backoff: (attempts: Int) -> Long = ::defaultBackoffSec,
) {
    private val lock = Any()
    private val draining = AtomicBoolean(false)

    /** `msg_id` -> entry, in enqueue order. Mirrors the durable store; the source of truth for reads. */
    private val pending = LinkedHashMap<String, PendingReportFrame>()

    /** Frames dropped because the backlog was full or the server refused them for good. */
    @Volatile
    var droppedCount: Int = 0
        private set

    init {
        synchronized(lock) {
            for (e in store.load()) pending[e.msgIdHex] = e
        }
    }

    val size: Int get() = synchronized(lock) { pending.size }

    fun snapshot(): List<PendingReportFrame> = synchronized(lock) { pending.values.toList() }

    /**
     * Capture a frame for sync. Returns false when the frame was already queued (idempotent by
     * `msg_id`) or is not a well-formed entry, so a caller can log honestly.
     *
     * The write happens here and now: after this returns, the frame survives a process kill. That is the
     * "never lose a captured frame" promise, and it is why this is called from the same place the frame
     * is handed to the BLE relay engine rather than from a later sweep.
     */
    fun enqueue(msgIdHex: String, frameHex: String, nowSec: Long): Boolean {
        if (msgIdHex.length != DirPendingFrameStore.MSG_ID_HEX_LEN) return false
        if (frameHex.isEmpty() || frameHex.length % 2 != 0) return false
        // Reject a non-hex frame here rather than at the server: the queue is not a validator, but it
        // must not persist junk that can never be decoded.
        runCatching { frameHex.hexToBytes() }.getOrElse { return false }
        synchronized(lock) {
            if (pending.containsKey(msgIdHex)) return false
            val entry = PendingReportFrame(msgIdHex, frameHex, nowSec, attempts = 0, nextAttemptAtSec = 0L)
            pending[msgIdHex] = entry
            store.upsert(entry)
            if (pending.size > maxPending) {
                // Bounded backlog: the oldest captured frames go first, and every drop is counted so the
                // log can say how many reports this phone had to give up on.
                pending.values.minByOrNull { it.enqueuedAtSec }?.let { oldest ->
                    pending.remove(oldest.msgIdHex)
                    store.remove(oldest.msgIdHex)
                    droppedCount++
                }
            }
        }
        return true
    }

    fun enqueue(msgIdHex: String, frame: ByteArray, nowSec: Long): Boolean =
        enqueue(msgIdHex, frame.toLowerHex(), nowSec)

    /** True when at least one frame is due right now, so a caller can skip opening a socket. */
    fun hasDue(nowSec: Long): Boolean =
        synchronized(lock) { pending.values.any { it.nextAttemptAtSec <= nowSec } }

    /** Seconds until the earliest scheduled retry, or null when nothing is waiting on a clock. */
    fun nextDueInSec(nowSec: Long): Long? =
        synchronized(lock) { pending.values.map { it.nextAttemptAtSec }.minOrNull()?.minus(nowSec) }

    /**
     * One pass over the due frames, in enqueue order, stopping at the first `401` (the whole install is
     * unauthenticated, so posting the rest would just burn requests).
     *
     * Re-entrant calls return an empty result: the service may fire a drain from several triggers and
     * only one may hold the socket.
     */
    fun drain(client: DeviceApiClient, nowSec: Long): DrainResult {
        if (!draining.compareAndSet(false, true)) return DrainResult()
        try {
            if (!client.configured) return DrainResult()
            val due = synchronized(lock) {
                pending.values.filter { it.nextAttemptAtSec <= nowSec }
            }
            if (due.isEmpty()) return DrainResult()
            var accepted = 0
            var rejected = 0
            var retry = 0
            var attempted = 0
            for (entry in due) {
                attempted++
                when (val outcome = client.postFrameHex(entry.frameHex)) {
                    is FramePostOutcome.Accepted -> {
                        accepted++
                        remove(entry.msgIdHex)
                    }
                    is FramePostOutcome.Rejected -> {
                        // The server decoded these exact bytes and refused them. Keeping the frame would
                        // mean retrying a decision that cannot change, so it leaves the queue and is
                        // counted. The report itself stays in ReportStore and on the phone's map.
                        rejected++
                        remove(entry.msgIdHex)
                    }
                    is FramePostOutcome.Retryable -> {
                        retry++
                        reschedule(entry, nowSec)
                    }
                    FramePostOutcome.Unauthorized -> {
                        // Re-enrollments are the client's business (once, then it gives up). Stopping the
                        // pass is what keeps an unauthenticated phone from looping over its backlog.
                        reschedule(entry, nowSec)
                        return DrainResult(attempted, accepted, rejected, retry + 1, stoppedUnauthorized = true)
                    }
                }
            }
            return DrainResult(attempted, accepted, rejected, retry, stoppedUnauthorized = false)
        } finally {
            draining.set(false)
        }
    }

    private fun remove(msgIdHex: String) {
        synchronized(lock) {
            pending.remove(msgIdHex)
            store.remove(msgIdHex)
        }
    }

    private fun reschedule(entry: PendingReportFrame, nowSec: Long) {
        val attempts = entry.attempts + 1
        val next = PendingReportFrame(
            msgIdHex = entry.msgIdHex,
            frameHex = entry.frameHex,
            enqueuedAtSec = entry.enqueuedAtSec,
            attempts = attempts,
            nextAttemptAtSec = nowSec + backoff(attempts),
        )
        synchronized(lock) {
            pending[entry.msgIdHex] = next
            store.upsert(next)
        }
    }

    companion object {
        /**
         * Matches the phone-side outbound queue's order of magnitude (SPEC §6.2, cap 256): a phone that
         * was offline for hours still holds its reports, and the oldest go first when it overflows.
         */
        const val MAX_PENDING = 256

        /**
         * 5 s, 15 s, 45 s, 2 min, then 5 min. Deterministic (no jitter) so a test can assert the schedule
         * and a log line is meaningful. The cap is well under a report's shortest TTL (20 min), so a
         * transient outage does not outlive the report it was carrying.
         */
        fun defaultBackoffSec(attempts: Int): Long {
            val steps = longArrayOf(5, 15, 45, 120, 300)
            return steps[min(attempts, steps.size).coerceAtLeast(1) - 1]
        }
    }
}
