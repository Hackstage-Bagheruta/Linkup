package org.linkup.app.ble

import android.bluetooth.BluetoothAdapter

/**
 * ANDROID-SCAN-RECOVERY-TRIGGERS (task cde45233): the adapter state broadcast, decoded in one pure place.
 *
 * Why this exists: BH2-04 restarts the scan after `onScanFailed`, and the synchronous `startScanning() == false`
 * path arms a recovery when the adapter is off. Neither covers the ordinary field case — the user turns
 * Bluetooth off in the quick settings, the service keeps a dead transport, and turning Bluetooth back on
 * produced no scan at all until something else happened to call `startScanning()`.
 *
 * The ruling for this task: a radio that is off is a **state, not a failure**, so it is driven by
 * `BluetoothAdapter.ACTION_STATE_CHANGED` rather than by polling or by inventing a scan failure. The decision
 * of what a broadcast means lives here so it can be unit-tested on the JVM; the service only registers the
 * receiver and dispatches.
 */
internal object BleAdapterEvents {

    /**
     * True when this broadcast means the radio has just gone away.
     *
     * [state] is the `EXTRA_STATE` extra. `ACTION_STATE_CHANGED` also fires for TURNING_ON / TURNING_OFF, and
     * those are deliberately not treated as either endpoint: arming a scan while the radio is mid-transition
     * only produces a `startScan()` that cannot succeed.
     */
    fun isAdapterOff(action: String?, state: Int): Boolean =
        action == BluetoothAdapter.ACTION_STATE_CHANGED && state == BluetoothAdapter.STATE_OFF

    /** True when this broadcast means the radio is usable again, i.e. the moment to scan. */
    fun isAdapterOn(action: String?, state: Int): Boolean =
        action == BluetoothAdapter.ACTION_STATE_CHANGED && state == BluetoothAdapter.STATE_ON
}
