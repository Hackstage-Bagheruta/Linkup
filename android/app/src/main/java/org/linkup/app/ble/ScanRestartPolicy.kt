package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-04): pure policy for starting BLE scans, used by [LinkUpGattClient].
 *
 * Two field failures motivate it:
 *
 * 1. **Restart storm.** `restartScanForUrgentDelivery()` does stop+start of *both* scanners so a
 *    pairing peer's next advert is reported immediately. It is called for every `FRIEND_REQ` we
 *    accept, and a `FRIEND_REQ` is a frame any nearby stranger can send. A few frames per second
 *    from one hostile or buggy phone therefore turn into a stop+start storm: radio churn, battery
 *    burn, and Android's scan-frequency quota (`SCAN_FAILED_SCANNING_TOO_FREQUENTLY`) kicks in on
 *    exactly the phone we are trying to deliver to.
 * 2. **Silent stop.** `ScanCallback.onScanFailed` only clears `isScanning` and logs. Nothing
 *    restarts the scan, so after one failure the relay is dead for the rest of the service
 *    lifetime while the UI still shows "connected".
 *
 * The policy is pure so both rules are unit-testable without a device.
 */
internal object ScanRestartPolicy {
    /** Two restarts closer together than this are coalesced into one. */
    const val MIN_RESTART_INTERVAL_MS: Long = 2_000L

    /** First recovery delay after a failed scan start. */
    const val BASE_BACKOFF_MS: Long = 5_000L

    /** Recovery never waits longer than this, so a transient failure cannot park the scan forever. */
    const val MAX_BACKOFF_MS: Long = 60_000L

    /**
     * True when a *voluntary* restart (urgent pairing delivery) may run now.
     *
     * @param lastStartMs elapsed-realtime stamp of the last scan start, or `null` if none yet.
     */
    fun mayRestartNow(
        nowMs: Long,
        lastStartMs: Long?,
        minIntervalMs: Long = MIN_RESTART_INTERVAL_MS,
    ): Boolean {
        if (lastStartMs == null) return true
        if (minIntervalMs <= 0L) return true
        // A backwards stamp (elapsedRealtime is monotonic, but be defensive) never blocks a restart.
        if (nowMs < lastStartMs) return true
        return nowMs - lastStartMs >= minIntervalMs
    }

    /**
     * Delay before recovery attempt number [failureStreak] (1-based), doubling from
     * [baseMs] and capped at [maxMs]. Returns `0` when there is nothing to recover from.
     */
    fun failureBackoffMs(
        failureStreak: Int,
        baseMs: Long = BASE_BACKOFF_MS,
        maxMs: Long = MAX_BACKOFF_MS,
    ): Long {
        if (failureStreak <= 0) return 0L
        var delay = baseMs.coerceAtLeast(1L)
        var step = 1
        while (step < failureStreak) {
            if (delay >= maxMs) return maxMs
            delay *= 2
            step += 1
        }
        return delay.coerceAtMost(maxMs)
    }
}
