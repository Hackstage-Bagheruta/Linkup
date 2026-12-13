package org.linkup.app.protocol

/**
 * BUGHUNT-2 (BH2-07, re-review 8490): orders seen-set snapshot writes by **snapshot age**, not by arrival at
 * the store.
 *
 * The defect this closes, in Rares' words: the deferred flush and [RelayEngine.flushSeenPersistence] take their
 * snapshot under the engine monitor and then write **outside** it (on purpose — that is where BH2-07's stall
 * was). Without this guard the write order is not the snapshot order: thread A can snapshot at t1, be
 * descheduled, and reach `store.save` after thread B has snapshotted at t2 > t1 and already written. A then
 * overwrites B, and B's frames are lost for good because `seenPersistDirty` is already false and nothing will
 * re-flush them. `FileSeenSetStore` serves both callers, but its own `synchronized` serialises *entry*, not
 * snapshot age — a lock cannot tell you which snapshot is newer.
 *
 * The fix is one ordered writer keyed by a monotonic generation assigned under the monitor at snapshot time:
 * a write whose generation is older than one already written is **rejected**, so the newest snapshot always
 * wins no matter how the threads interleave.
 *
 * Lock order: the engine monitor (snapshot, generation) is always released or held *before* this guard, never
 * taken while holding it — so `monitor -> guard` is the only nesting and there is no deadlock. Holding the
 * guard across `store.save` is deliberate: it is the "one writer" half of the guarantee. It does not hold the
 * engine monitor, so the BLE handler thread is not blocked by a deferred write.
 */
internal class SeenPersistWriteGuard {

    private var lastWrittenGeneration: Long = 0L

    /**
     * Writes [action] unless [generation] is older than a generation already written.
     *
     * @return true when the action ran, false when this snapshot was stale and skipped.
     */
    @Synchronized
    fun write(generation: Long, action: () -> Unit): Boolean {
        if (generation < lastWrittenGeneration) return false
        action()
        lastWrittenGeneration = generation
        return true
    }
}
