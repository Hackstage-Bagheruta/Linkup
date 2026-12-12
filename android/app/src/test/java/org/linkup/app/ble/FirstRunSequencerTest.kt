package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Test

class FirstRunSequencerTest {

    private fun step(
        hasUsername: Boolean = true,
        sdkInt: Int = 34,
        notifGranted: Boolean = false,
        notifPrompted: Boolean = false,
        bleGranted: Boolean = false,
        bleRequested: Boolean = false,
    ) = FirstRunSequencer.nextStep(
        hasUsername = hasUsername,
        sdkInt = sdkInt,
        isNotificationPermissionGranted = notifGranted,
        notificationsAlreadyPrompted = notifPrompted,
        hasBluetoothPermissions = bleGranted,
        bluetoothRequestedThisSession = bleRequested,
    )

    @Test
    fun freshInstallRunsUsernameThenNotificationsThenBluetoothThenDone() {
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false))
        assertEquals(FirstRunStep.NOTIFICATIONS, step())
        // After "Allow" (granted) or "Not now" (prompted once) -> Bluetooth, never in parallel.
        assertEquals(FirstRunStep.BLUETOOTH, step(notifGranted = true))
        assertEquals(FirstRunStep.BLUETOOTH, step(notifPrompted = true))
        assertEquals(FirstRunStep.DONE, step(notifPrompted = true, bleRequested = true))
        assertEquals(FirstRunStep.DONE, step(notifGranted = true, bleGranted = true))
    }

    @Test
    fun usernameAlwaysComesBeforeNotifications() {
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false, notifGranted = false))
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false, bleGranted = true))
    }

    @Test
    fun belowApi33SkipsNotificationPromptStraightToBluetooth() {
        assertEquals(FirstRunStep.BLUETOOTH, step(sdkInt = 32))
        assertEquals(FirstRunStep.DONE, step(sdkInt = 32, bleGranted = true))
    }

    @Test
    fun returningUserWithPermissionsIsDoneWithoutPrompts() {
        assertEquals(FirstRunStep.DONE, step(notifGranted = true, notifPrompted = true, bleGranted = true))
    }
}
