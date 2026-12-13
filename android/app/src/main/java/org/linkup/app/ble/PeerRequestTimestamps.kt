package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import java.util.concurrent.ConcurrentHashMap

/**
 * BUGHUNT-2 (BH2-01): per-friend LOC bookkeeping that is written from the BLE worker thread and read
 * from the main thread.
 *
 * A `LOC` frame arrives on the GATT server callback, is handed to the worker executor, and lands in
 * `LinkUpBleService.handleIncomingLoc`, which records the request time for the 2 s answer floor. The
 * same table is read and pruned by `runLocationSharingTick`, which runs on the main thread from the
 * 1 s `pairingTickRunnable`. With a plain `HashMap` a `put` on the worker while the main thread is
 * inside `entries.removeAll { ... }` throws `ConcurrentModificationException` **on the main thread**,
 * which is an uncaught exception in a `Handler` callback: the app dies. Trigger surface is a paired
 * friend whose LOC arrives at the same instant as the tick — i.e. normal operation, not abuse.
 *
 * Backed by a [ConcurrentHashMap]: reads are lock-free, pruning is weakly consistent, and a concurrent
 * write can never turn into an exception.
 */
internal class PeerRequestTimestamps {
    private val lastReqAtSec = ConcurrentHashMap<Bytes8, Long>()

    /** Records that [peerId] asked for a fix at [nowSec]. */
    fun note(peerId: Bytes8, nowSec: Long) {
        lastReqAtSec[peerId] = nowSec
    }

    /** Last request time of [peerId], or `null` when it never asked (or the entry was pruned). */
    fun at(peerId: Bytes8): Long? = lastReqAtSec[peerId]

    /**
     * Drops requests older than [maxAgeSec] at [nowSec].
     *
     * @return number of removed entries, for logging/tests.
     */
    fun pruneOlderThan(nowSec: Long, maxAgeSec: Long): Int {
        var removed = 0
        val it = lastReqAtSec.entries.iterator()
        while (it.hasNext()) {
            val entry = it.next()
            if (nowSec - entry.value > maxAgeSec) {
                it.remove()
                removed += 1
            }
        }
        return removed
    }

    fun forget(peerId: Bytes8) {
        lastReqAtSec.remove(peerId)
    }

    fun clear() = lastReqAtSec.clear()

    fun size(): Int = lastReqAtSec.size
}
