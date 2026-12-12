package org.linkup.app.ble

/**
 * Pure policy for dynamic registration of system BluetoothAdapter.ACTION_STATE_CHANGED broadcasts.
 *
 * On Android 13+ (API 33 / TIRAMISU), system broadcasts require Context.RECEIVER_EXPORTED;
 * registering with RECEIVER_NOT_EXPORTED drops system radio-state transitions.
 */
object BluetoothStateReceiverPolicy {
    const val ANDROID_TIRAMISU_API = 33

    fun requiresExportedFlag(sdkInt: Int): Boolean = sdkInt >= ANDROID_TIRAMISU_API
}
