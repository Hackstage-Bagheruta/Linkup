package org.linkup.app.ble

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BluetoothStateReceiverPolicyTest {

    @Test
    fun requiresExportedFlagOnApi33PlusForSystemBluetoothBroadcast() {
        assertFalse(BluetoothStateReceiverPolicy.requiresExportedFlag(31))
        assertFalse(BluetoothStateReceiverPolicy.requiresExportedFlag(32))
        assertTrue(BluetoothStateReceiverPolicy.requiresExportedFlag(33))
        assertTrue(BluetoothStateReceiverPolicy.requiresExportedFlag(35))
    }
}
