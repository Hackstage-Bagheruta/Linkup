package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * P1 `11a6cd45` first-run order: **username (LOW-8) -> one Bluetooth explainer -> done**.
 *
 * Anything optional (Camera, Map Location, Notifications) is requested just in time from its own feature, so it
 * must never appear in this sequence (audit §5.1). The previous NOTIFICATIONS step — NOTIF-1 `ad6ae510` — was
 * replaced by the just-in-time offer on the Announcements page (audit §6.4).
 */
class FirstRunSequencerTest {

    private fun step(
        hasUsername: Boolean = true,
        bleGranted: Boolean = false,
        bleRequested: Boolean = false,
    ) = FirstRunSequencer.nextStep(
        hasUsername = hasUsername,
        hasBluetoothPermissions = bleGranted,
        bluetoothRequestedThisSession = bleRequested,
    )

    @Test
    fun freshInstallRunsUsernameThenASingleBluetoothStep() {
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false))
        assertEquals(FirstRunStep.BLUETOOTH, step())
    }

    @Test
    fun answeringTheBluetoothCardFinishesOnboardingEitherWay() {
        // "Enable Bluetooth" -> permissions granted or the OS dialog answered -> done.
        assertEquals(FirstRunStep.DONE, step(bleGranted = true))
        // "Not now" -> Limited Read-Only Mode, and the card is not shown again this session.
        assertEquals(FirstRunStep.DONE, step(bleRequested = true))
    }

    @Test
    fun usernameAlwaysComesBeforeTheBluetoothCard() {
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false))
        assertEquals(FirstRunStep.USERNAME, step(hasUsername = false, bleRequested = true))
    }

    @Test
    fun optionalPermissionsAreNotPartOfTheFirstRun() {
        // The enum is the contract: only these three steps exist, and none of them is CAMERA / LOCATION /
        // NOTIFICATIONS — those are just-in-time from their own feature.
        assertEquals(
            listOf(FirstRunStep.USERNAME, FirstRunStep.BLUETOOTH, FirstRunStep.DONE),
            FirstRunStep.entries.toList(),
        )
    }

    @Test
    fun returningUserWithPermissionsIsDoneWithoutAnyPrompt() {
        assertEquals(FirstRunStep.DONE, step(bleGranted = true))
    }

    @Test
    fun skippedBluetoothDoesNotReopenTheCardOnTheSameSession() {
        assertTrue(step(bleRequested = true) == FirstRunStep.DONE)
        assertFalse(step(bleGranted = true) == FirstRunStep.BLUETOOTH)
    }
}
