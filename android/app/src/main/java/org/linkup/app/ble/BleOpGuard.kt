package org.linkup.app.ble

/**
 * BUGHUNT-2 (BH2-02/BH2-03): every Android BLE call below can throw even though the caller checked
 * the permission and the adapter state a few instructions earlier:
 *
 * - `BluetoothLeScanner.startScan` / `BluetoothGatt.readCharacteristic` / `writeCharacteristic` /
 *   `discoverServices` / `requestMtu` / `BluetoothDevice.connectGatt` throw [SecurityException] when
 *   `BLUETOOTH_SCAN`/`BLUETOOTH_CONNECT` is revoked while the foreground service is already running
 *   (user toggles it off in Settings, "Nearby devices" permission is auto-revoked by the OS for an
 *   unused app, MDM policy change, or a restore onto a new phone).
 * - The same calls throw [IllegalStateException] when the Bluetooth adapter is switched off or a
 *   scan/advertise is already registered.
 *
 * Those sites run on the `LinkUpBleClient` HandlerThread and in `Service.onStartCommand`, i.e. with
 * no `try` above them, so an uncaught exception there takes the whole process down. The app's
 * contract is that nothing a user (or a stranger's frame) can trigger may crash the phone, so the
 * calls are funnelled through this guard: it turns the two documented failures into a close reason
 * the BLE session can log and tear down cleanly, and lets anything genuinely unexpected propagate
 * instead of hiding a real bug.
 */
internal object BleOpGuard {
    /** Adapter was switched off (or a scan/advertise was already registered) between check and call. */
    const val REASON_ADAPTER_OFF = "adapter_off"

    /** A BLUETOOTH_* runtime permission was revoked between our check and the call. */
    const val REASON_PERMISSION_REVOKED = "permission_revoked"

    /**
     * Runs [op].
     *
     * @return `null` when [op] returned normally, otherwise the close reason for the failure.
     */
    fun guard(op: () -> Unit): String? =
        try {
            op()
            null
        } catch (_: SecurityException) {
            REASON_PERMISSION_REVOKED
        } catch (_: IllegalStateException) {
            REASON_ADAPTER_OFF
        }

    /**
     * Same as [guard] but for calls whose only documented failure is a revoked permission
     * (e.g. `BluetoothGattServer.close()`), keeping any other exception visible.
     */
    fun guardPermission(op: () -> Unit): String? =
        try {
            op()
            null
        } catch (_: SecurityException) {
            REASON_PERMISSION_REVOKED
        }
}
