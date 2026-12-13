package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * BUGHUNT-2 (BH2-02/BH2-03): the BLE platform calls that can throw on a revoked permission or a
 * toggled adapter must be converted into a close reason, never into an uncaught exception on the BLE
 * handler thread / the main thread.
 */
class BleOpGuardTest {

    @Test
    fun successReturnsNull() {
        var ran = false
        assertNull(BleOpGuard.guard { ran = true })
        assertEquals(true, ran)
    }

    @Test
    fun revokedConnectPermissionIsConverted() {
        // BluetoothGatt.writeCharacteristic / connectGatt on API 31+ without BLUETOOTH_CONNECT.
        val reason = BleOpGuard.guard { throw SecurityException("Need BLUETOOTH_CONNECT permission") }
        assertEquals(BleOpGuard.REASON_PERMISSION_REVOKED, reason)
    }

    @Test
    fun adapterSwitchedOffIsConverted() {
        // BluetoothLeScanner.startScan with the adapter off, or a double startScan.
        val reason = BleOpGuard.guard { throw IllegalStateException("Bluetooth is not enabled") }
        assertEquals(BleOpGuard.REASON_ADAPTER_OFF, reason)
    }

    @Test
    fun permissionOnlyGuardLeavesAdapterErrorsVisible() {
        assertNull(BleOpGuard.guardPermission { })
        assertEquals(
            BleOpGuard.REASON_PERMISSION_REVOKED,
            BleOpGuard.guardPermission { throw SecurityException("closed") },
        )
        // close() has no documented IllegalStateException path, so a programming error must still be loud.
        var escaped = false
        try {
            BleOpGuard.guardPermission { throw IllegalStateException("boom") }
        } catch (_: IllegalStateException) {
            escaped = true
        }
        assertEquals("unexpected exceptions must not be swallowed", true, escaped)
    }

    @Test
    fun unexpectedExceptionsAreNotSwallowed() {
        var escaped = false
        try {
            // A NullPointerException here means a real bug (e.g. a null gatt), not a permission event.
            BleOpGuard.guard { throw NullPointerException("gatt") }
        } catch (_: NullPointerException) {
            escaped = true
        }
        assertEquals(true, escaped)
    }
}
