package org.linkup.app.ble

import android.bluetooth.BluetoothAdapter
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.BluetoothStateReceiverCompat
import org.linkup.app.ui.ReleaseWording
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * 5d0086e3 regression coverage for MainActivity's BluetoothAdapter.ACTION_STATE_CHANGED receiver:
 * - API 33+ uses RECEIVER_NOT_EXPORTED (receives protected system broadcasts, blocks 3rd-party spoofing)
 * - Unrelated actions are ignored
 * - STATE_OFF / STATE_ON transitions drive warning visibility and resume-on-ON policy
 */
@RunWith(RobolectricTestRunner::class)
class BluetoothStateReceiverTest {

    @Test
    @Config(sdk = [Build.VERSION_CODES.UPSIDE_DOWN_CAKE])
    fun api34RegistersWithReceiverNotExportedAndHandlesStateTransitions() {
        val app = RuntimeEnvironment.getApplication()
        val receivedStates = mutableListOf<Int>()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                BluetoothStateReceiverCompat.extractAdapterState(intent)?.let { receivedStates.add(it) }
            }
        }

        BluetoothStateReceiverCompat.register(app, receiver, sdkInt = Build.VERSION_CODES.UPSIDE_DOWN_CAKE)

        val wrappers = shadowOf(app).registeredReceivers.filter { it.broadcastReceiver === receiver }
        assertEquals(1, wrappers.size)
        val flags = wrappers.single().flags
        assertTrue((flags and Context.RECEIVER_NOT_EXPORTED) != 0)
        assertEquals(0, flags and Context.RECEIVER_EXPORTED)
        assertTrue(wrappers.single().intentFilter.hasAction(BluetoothAdapter.ACTION_STATE_CHANGED))

        // Unrelated broadcast is ignored
        assertNull(BluetoothStateReceiverCompat.extractAdapterState(Intent("com.example.UNRELATED")))
        app.sendBroadcast(Intent("com.example.UNRELATED"))
        shadowOf(app.mainLooper).idle()
        assertTrue(receivedStates.isEmpty())

        // Bluetooth OFF -> warning shown; Bluetooth ON -> warning cleared & auto-start eligible
        app.sendBroadcast(
            Intent(BluetoothAdapter.ACTION_STATE_CHANGED)
                .putExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.STATE_OFF),
        )
        app.sendBroadcast(
            Intent(BluetoothAdapter.ACTION_STATE_CHANGED)
                .putExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.STATE_ON),
        )
        shadowOf(app.mainLooper).idle()

        assertEquals(listOf(BluetoothAdapter.STATE_OFF, BluetoothAdapter.STATE_ON), receivedStates)
        assertTrue(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = true, isBluetoothEnabled = false))
        assertFalse(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = false, isBluetoothEnabled = false))
        assertTrue(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = true,
                hasBlePermissions = true,
                isBluetoothEnabled = true,
                isTransportRunning = false,
            ),
        )

        app.unregisterReceiver(receiver)
    }

    @Test
    @Config(sdk = [Build.VERSION_CODES.R])
    fun preTiramisuRegistersActionStateChangedFilter() {
        val app = RuntimeEnvironment.getApplication()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) = Unit
        }

        BluetoothStateReceiverCompat.register(app, receiver, sdkInt = Build.VERSION_CODES.R)

        val wrappers = shadowOf(app).registeredReceivers.filter { it.broadcastReceiver === receiver }
        assertEquals(1, wrappers.size)
        assertTrue(wrappers.single().intentFilter.hasAction(BluetoothAdapter.ACTION_STATE_CHANGED))

        app.unregisterReceiver(receiver)
    }
}
