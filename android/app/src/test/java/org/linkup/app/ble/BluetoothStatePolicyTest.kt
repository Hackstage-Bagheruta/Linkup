package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ui.ReleaseWording

/**
 * 8c81b5d5 Android unit tests: Bluetooth-off warning, off/on transitions, permission denial
 * separation, return-from-Settings recovery, and system enable route selection.
 */
class BluetoothStatePolicyTest {

    @Test
    fun bluetoothOffShowsWarningAndClearsWhenTurnedOn() {
        // Permissions granted, Bluetooth OFF -> BLUETOOTH_OFF + persistent warning
        assertEquals(
            ReleaseWording.RadarPillState.BLUETOOTH_OFF,
            ReleaseWording.radarStatusState(
                isTransportRunning = false,
                hasBlePermissions = true,
                isBluetoothEnabled = false,
            ),
        )
        assertEquals(
            ReleaseWording.BLUETOOTH_OFF_PILL,
            ReleaseWording.radarStatusText(
                isTransportRunning = false,
                hasBlePermissions = true,
                isBluetoothEnabled = false,
            ),
        )
        assertTrue(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = true, isBluetoothEnabled = false))
        assertEquals(
            "Bluetooth is off. Turn it on to find friends and send nearby messages.",
            ReleaseWording.BLUETOOTH_OFF_WARNING,
        )

        // Bluetooth turned ON -> warning clears; once transport starts -> ACTIVE
        assertFalse(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = true, isBluetoothEnabled = true))
        assertEquals(
            ReleaseWording.RadarPillState.ACTIVE,
            ReleaseWording.radarStatusState(
                isTransportRunning = true,
                hasBlePermissions = true,
                isBluetoothEnabled = true,
            ),
        )
    }

    @Test
    fun permissionDenialIsModeledSeparatelyFromBluetoothOff() {
        // Even if Bluetooth radio is off, missing permissions show PERMISSIONS_NEEDED, not BT-off banner
        assertEquals(
            ReleaseWording.RadarPillState.PERMISSIONS_NEEDED,
            ReleaseWording.radarStatusState(
                isTransportRunning = false,
                hasBlePermissions = false,
                isBluetoothEnabled = false,
            ),
        )
        assertFalse(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = false, isBluetoothEnabled = false))
        assertFalse(ReleaseWording.shouldShowBluetoothOffWarning(hasBlePermissions = false, isBluetoothEnabled = true))
    }

    @Test
    fun returnFromSettingsAutoStartsOnlyWhenOnboardingDonePermsGrantedAndRadioOn() {
        // Still in username onboarding -> do not auto-start BLE yet
        assertFalse(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = false,
                hasBlePermissions = true,
                isBluetoothEnabled = true,
                isTransportRunning = false,
            ),
        )
        // Permissions denied -> do not auto-start
        assertFalse(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = true,
                hasBlePermissions = false,
                isBluetoothEnabled = true,
                isTransportRunning = false,
            ),
        )
        // Returned from Settings with Bluetooth still off -> stay off, keep warning
        assertFalse(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = true,
                hasBlePermissions = true,
                isBluetoothEnabled = false,
                isTransportRunning = false,
            ),
        )
        // Returned from Settings with Bluetooth ON -> auto-start transport to clear warning
        assertTrue(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = true,
                hasBlePermissions = true,
                isBluetoothEnabled = true,
                isTransportRunning = false,
            ),
        )
        // Already running -> no-op
        assertFalse(
            BluetoothStatePolicy.shouldAutoStartTransportOnResume(
                hasUsername = true,
                hasBlePermissions = true,
                isBluetoothEnabled = true,
                isTransportRunning = true,
            ),
        )
    }

    @Test
    fun enableRouteRespectsApi31BluetoothConnectPermission() {
        assertEquals(
            BluetoothEnableRoute.SYSTEM_ENABLE_PROMPT,
            BluetoothStatePolicy.enableRoute(sdkInt = 34, hasBluetoothConnectPermission = true),
        )
        assertEquals(
            BluetoothEnableRoute.OPEN_BLUETOOTH_SETTINGS,
            BluetoothStatePolicy.enableRoute(sdkInt = 31, hasBluetoothConnectPermission = false),
        )
        assertEquals(
            BluetoothEnableRoute.SYSTEM_ENABLE_PROMPT,
            BluetoothStatePolicy.enableRoute(sdkInt = 30, hasBluetoothConnectPermission = false),
        )
    }
}
