package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-04, review finding "late `onScanFailed` after `stopScanning`"): the decision
 * "may a scheduled scan-recovery restart the scan now?".
 *
 * The pre-fix recovery runnable checked only `isScanning` and the permissions. A `onScanFailed`
 * delivered **after** an explicit stop (the scanner we just stopped reports late, or the service is
 * shutting down) therefore re-armed a recovery that restarted the scan: the user tapped Stop and the
 * relay quietly came back, burning battery and Android's scan-frequency quota.
 *
 * The guard fixes that with two facts a stale callback cannot fake:
 *
 *  - a monotonic **generation**, bumped by every start *and* every stop request, so a recovery
 *    scheduled before the last transition is stale by construction;
 *  - the **desired** state (running or stopped), which only an explicit start/stop request changes —
 *    a callback never does.
 *
 * Recovery is allowed only when the generation still matches, the service still *wants* to scan, no
 * scan is running, and the permissions are still there. Everything is decided here rather than inside
 * `LinkUpGattClient`, so the rule is unit-testable without a device (BH2 convention: pure policy +
 * a harness in the test, see `ConnectionRankingTest`).
 *
 * Threading: `LinkUpGattClient` touches this from its BLE handler thread and from the service's
 * stop/destroy path, so the methods are synchronized.
 */
internal class ScanDesiredStateGuard {

    private var generation: Long = 0L
    private var desiredRunning: Boolean = false

    /** Records an explicit start request (call it before the radio work) and returns the new generation. */
    @Synchronized
    fun noteStartRequested(): Long {
        generation += 1
        desiredRunning = true
        return generation
    }

    /** Records an explicit stop request (user Stop, unbind, service destroy) and returns the generation. */
    @Synchronized
    fun noteStopRequested(): Long {
        generation += 1
        desiredRunning = false
        return generation
    }

    @Synchronized
    fun currentGeneration(): Long = generation

    @Synchronized
    fun isDesiredRunning(): Boolean = desiredRunning

    /**
     * The whole BH2-04 rule in one place, called by the single recovery runnable.
     *
     * @param scheduledGeneration the generation the recovery was armed under
     * @param isScanning whether a scan is already running (nothing to recover)
     * @param hasPermissions whether `BLUETOOTH_SCAN` + `BLUETOOTH_CONNECT` are still granted
     */
    @Synchronized
    fun mayRunRecovery(scheduledGeneration: Long, isScanning: Boolean, hasPermissions: Boolean): Boolean =
        desiredRunning && scheduledGeneration == generation && !isScanning && hasPermissions

    /**
     * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): may an **external** trigger (the adapter coming back on) start
     * a scan now?
     *
     * Deliberately a separate predicate from [mayRunRecovery], because the trigger has no scheduled generation
     * to match: the broadcast is current by definition. What it must still respect are the ruling's bounds —
     * the scan must be wanted, nothing may already be scanning, the permissions must be there (no retry storm
     * for a scan that cannot be granted), and the consecutive-failure cap must not be exhausted, so a flapping
     * adapter cannot spin.
     */
    @Synchronized
    fun mayRunAdapterRecovery(isScanning: Boolean, hasPermissions: Boolean, failureStreak: Int): Boolean =
        desiredRunning && !isScanning && hasPermissions && ScanRestartPolicy.shouldKeepRetrying(failureStreak)
}
