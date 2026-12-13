package org.linkup.app.ble

import android.bluetooth.BluetoothAdapter
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): what a Bluetooth state broadcast means.
 *
 * The ruling is that a radio that is off is a *state, not a failure*, so this is the trigger that restarts the
 * scan after the user flips Bluetooth back on. The TURNING_* states are deliberately not endpoints: arming a
 * scan while the radio is mid-transition only produces a `startScan()` that cannot succeed.
 */
class BleAdapterEventsTest {

    @Test
    fun stateOnIsTheMomentToScan() {
        assertTrue(BleAdapterEvents.isAdapterOn(BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothAdapter.STATE_ON))
        assertFalse(BleAdapterEvents.isAdapterOff(BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothAdapter.STATE_ON))
    }

    @Test
    fun stateOffIsRecognisedButIsNotAnAttempt() {
        assertTrue(BleAdapterEvents.isAdapterOff(BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothAdapter.STATE_OFF))
        assertFalse(BleAdapterEvents.isAdapterOn(BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothAdapter.STATE_OFF))
    }

    @Test
    fun theTransitionsInBetweenAreNotEndpoints() {
        for (state in listOf(BluetoothAdapter.STATE_TURNING_ON, BluetoothAdapter.STATE_TURNING_OFF)) {
            assertFalse("state $state must not start a scan", BleAdapterEvents.isAdapterOn(BluetoothAdapter.ACTION_STATE_CHANGED, state))
            assertFalse("state $state must not arm an attempt", BleAdapterEvents.isAdapterOff(BluetoothAdapter.ACTION_STATE_CHANGED, state))
        }
    }

    @Test
    fun anotherBroadcastWithTheSameExtraIsIgnored() {
        // EXTRA_STATE rides on several broadcasts; only ACTION_STATE_CHANGED is ours.
        assertFalse(BleAdapterEvents.isAdapterOn("android.bluetooth.adapter.action.CONNECTION_STATE_CHANGED", BluetoothAdapter.STATE_ON))
        assertFalse(BleAdapterEvents.isAdapterOff("android.bluetooth.adapter.action.SCAN_MODE_CHANGED", BluetoothAdapter.STATE_OFF))
        assertFalse(BleAdapterEvents.isAdapterOn(null, BluetoothAdapter.STATE_ON))
        assertFalse(BleAdapterEvents.isAdapterOn(BluetoothAdapter.ACTION_STATE_CHANGED, BluetoothAdapter.ERROR))
    }
}
