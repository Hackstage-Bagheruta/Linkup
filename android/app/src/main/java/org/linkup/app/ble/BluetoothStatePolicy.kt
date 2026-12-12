package org.linkup.app.ble

/**
 * Pure state & action rules for 8c81b5d5 ("Warn users when Bluetooth is off") on Android.
 *
 * - Keeps Bluetooth radio off distinct from runtime permission denial.
 * - Uses supported system enable prompt (ACTION_REQUEST_ENABLE) only when BLUETOOTH_CONNECT
 *   is granted on API 31+ (or on API < 31), falling back to ACTION_BLUETOOTH_SETTINGS otherwise.
 * - Respects first-run onboarding (LOW-8 / 11a6cd45) before auto-starting BLE on foreground return.
 */
enum class BluetoothEnableRoute {
    SYSTEM_ENABLE_PROMPT,
    OPEN_BLUETOOTH_SETTINGS,
}

object BluetoothStatePolicy {

    /**
     * Chooses the supported Android system route to let the user enable Bluetooth.
     * Never implies LinkUp can enable Bluetooth directly without system/user action.
     */
    fun enableRoute(sdkInt: Int, hasBluetoothConnectPermission: Boolean): BluetoothEnableRoute =
        if (sdkInt >= 31 && !hasBluetoothConnectPermission) {
            BluetoothEnableRoute.OPEN_BLUETOOTH_SETTINGS
        } else {
            BluetoothEnableRoute.SYSTEM_ENABLE_PROMPT
        }

    /**
     * When returning to foreground/Settings or receiving STATE_ON, auto-start BLE transport
     * only if onboarding is complete, permissions are granted, Bluetooth is on, and transport is idle.
     */
    fun shouldAutoStartTransportOnResume(
        hasUsername: Boolean,
        hasBlePermissions: Boolean,
        isBluetoothEnabled: Boolean,
        isTransportRunning: Boolean,
    ): Boolean = hasUsername && hasBlePermissions && isBluetoothEnabled && !isTransportRunning
}
