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
     * BH2-04 (review): recovery is **bounded**. Without a cap, a phone whose scan can never start
     * (adapter stuck, vendor quota, revoked permission race) retries forever: 5 s, 10 s, 20 s, 40 s,
     * 60 s, 60 s, … — radio churn for the rest of the service lifetime, and the streak never resets
     * because no start ever succeeds. After [MAX_RECOVERY_ATTEMPTS] consecutive failures the client
     * stops re-arming and leaves the transport down until the next explicit start (user Start, adapter
     * back on, service restart), which is the honest state instead of a silent retry storm.
     *
     * This only bites if the streak survives a start that "succeeded": see [nextFailureStreak], because a scan
     * that fails *asynchronously* is the case this cap is really for.
     */
    const val MAX_RECOVERY_ATTEMPTS: Int = 6

    /** True while another recovery attempt is still justified for this consecutive-failure streak. */
    fun shouldKeepRetrying(failureStreak: Int, maxAttempts: Int = MAX_RECOVERY_ATTEMPTS): Boolean =
        failureStreak < maxAttempts.coerceAtLeast(1)

    /**
     * A scan that survived this long counts as healthy even if it reported no advert yet (a quiet venue, the
     * friend out of range): the radio demonstrably works.
     */
    const val STABLE_SCAN_MS: Long = 30_000L

    /**
     * BH2-04 (re-review 8490): the streak for the *next* recovery, given what the failed scan actually proved.
     *
     * `startScan()` returning without throwing is **not** evidence that scanning works — the failure that
     * matters (`onScanFailed`) is asynchronous and can arrive milliseconds later. Resetting the streak on the
     * call alone made the cap unreachable for exactly the phones the cap exists for: start, fail, back off 5 s
     * at streak 1, start, fail, back off 5 s at streak 1, forever. So only real evidence resets it — a scan
     * result arriving, or a scan that ran for [STABLE_SCAN_MS].
     *
     * @param previousStreak the streak carried in
     * @param ranForMs how long the failed scan had been running, or `null` when it never started
     * @param sawResult whether the scan produced at least one result before failing
     * @return the streak to back off from (1 = this failure starts a fresh streak)
     */
    fun nextFailureStreak(previousStreak: Int, ranForMs: Long?, sawResult: Boolean): Int {
        val healthy = sawResult || (ranForMs != null && ranForMs >= STABLE_SCAN_MS)
        if (healthy) return 1
        return previousStreak.coerceAtLeast(0) + 1
    }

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
