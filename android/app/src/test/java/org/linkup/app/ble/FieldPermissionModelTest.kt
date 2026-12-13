package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.FieldPermissionModel.Action
import org.linkup.app.ble.FieldPermissionModel.Capability
import org.linkup.app.ble.FieldPermissionModel.Liveness
import org.linkup.app.ble.FieldPermissionModel.Precision
import org.linkup.app.ble.FieldPermissionModel.State

/**
 * FIELD-PERMISSION-AUDIT (Android half): the pure three-state capability model, on the JVM only.
 *
 * No Robolectric, no `Context`, no device: the whole decision surface is plain Kotlin, which is the
 * point of [FieldPermissionModel]. The Android glue ([FieldReadinessReader]) is a thin adapter and is
 * covered by the manifest guard + the wiring tests, not faked here.
 *
 * The bug these tests pin: a missing permission used to be **silently inert** — no row said "denied",
 * no row said "never asked", nothing said "allowed but producing no samples". Each of those now has a
 * distinct answer and its own test.
 */
class FieldPermissionModelTest {

    private fun status(
        capability: Capability,
        state: State,
        action: Action = Action.NONE,
        precision: Precision = Precision.NONE,
        required: Boolean = true,
    ) = FieldPermissionModel.CapabilityStatus(capability, state, action, precision, required)

    // MARK: - 1. Three states, per capability

    @Test
    fun everyCapabilityCanReportAllThreeStates() {
        for (capability in Capability.values()) {
            assertEquals(
                "$capability granted must read GRANTED",
                State.GRANTED,
                FieldPermissionModel.state(granted = true, askedBefore = false),
            )
            // Never asked = no decision recorded. Android has no notDetermined constant; we derive it.
            assertEquals(
                "$capability never-asked must read NOT_DETERMINED",
                State.NOT_DETERMINED,
                FieldPermissionModel.state(granted = false, askedBefore = false),
            )
            // Asked (or the OS recorded a refusal) and still not granted.
            assertEquals(
                "$capability refused-after-asking must read DENIED",
                State.DENIED,
                FieldPermissionModel.state(granted = false, askedBefore = true),
            )
        }
    }

    @Test
    fun theRequirementCapabilitiesAreAllModelled() {
        // The exact list from the requirement, mapped to the enum. Loop 1 model drift.
        val required = setOf(
            Capability.BLUETOOTH_SCAN,
            Capability.BLUETOOTH_CONNECT,
            Capability.BLUETOOTH_ADVERTISE,
            Capability.LOCATION,
            Capability.ACTIVITY_RECOGNITION,
            Capability.CAMERA,
            Capability.NOTIFICATIONS,
        )
        assertEquals(required, Capability.values().toSet())
    }

    // MARK: - 2. The API-level gate (install-time vs runtime)

    @Test
    fun bluetoothCapabilitiesAreRuntimeOnlyFromApi31() {
        // API 30 and below: BLUETOOTH_* is install-time, so "not granted" is meaningless there.
        assertEquals(
            State.GRANTED,
            FieldPermissionModel.stateFor(Capability.BLUETOOTH_SCAN, 30, granted = false, askedBefore = false),
        )
        assertEquals(
            State.NOT_DETERMINED,
            FieldPermissionModel.stateFor(Capability.BLUETOOTH_SCAN, 31, granted = false, askedBefore = false),
        )
        assertFalse(FieldPermissionModel.isRuntimeOn(Capability.BLUETOOTH_ADVERTISE, 30))
        assertTrue(FieldPermissionModel.isRuntimeOn(Capability.BLUETOOTH_ADVERTISE, 31))
    }

    @Test
    fun notificationsAreRuntimeOnlyFromApi33() {
        assertEquals(
            State.GRANTED,
            FieldPermissionModel.stateFor(Capability.NOTIFICATIONS, 32, granted = false, askedBefore = false),
        )
        assertEquals(
            State.NOT_DETERMINED,
            FieldPermissionModel.stateFor(Capability.NOTIFICATIONS, 33, granted = false, askedBefore = false),
        )
    }

    @Test
    fun activityRecognitionIsRuntimeFromApi29() {
        assertEquals(
            State.GRANTED,
            FieldPermissionModel.stateFor(Capability.ACTIVITY_RECOGNITION, 28, false, false),
        )
        assertEquals(
            State.NOT_DETERMINED,
            FieldPermissionModel.stateFor(Capability.ACTIVITY_RECOGNITION, 29, false, false),
        )
    }

    // MARK: - 3. Permission names (what the dialog actually asks for)

    @Test
    fun eachBluetoothCapabilityNamesItsOwnPermissionOnApi31Plus() {
        assertEquals(
            listOf("android.permission.BLUETOOTH_SCAN"),
            FieldPermissionModel.permissionNames(Capability.BLUETOOTH_SCAN, 31),
        )
        assertEquals(
            listOf("android.permission.BLUETOOTH_CONNECT"),
            FieldPermissionModel.permissionNames(Capability.BLUETOOTH_CONNECT, 31),
        )
        assertEquals(
            listOf("android.permission.BLUETOOTH_ADVERTISE"),
            FieldPermissionModel.permissionNames(Capability.BLUETOOTH_ADVERTISE, 31),
        )
    }

    @Test
    fun legacyApisAskForLocationBecauseTheOsGatesScanOnIt() {
        val names = FieldPermissionModel.permissionNames(Capability.BLUETOOTH_SCAN, 30)
        assertTrue(names.contains("android.permission.ACCESS_FINE_LOCATION"))
        // RADAR-3 §3.1: FINE without COARSE is silently ignored on 12+, and the same pair is required here.
        assertTrue(names.contains("android.permission.ACCESS_COARSE_LOCATION"))
    }

    @Test
    fun locationAlwaysAsksForBothFineAndCoarse() {
        assertEquals(
            listOf("android.permission.ACCESS_FINE_LOCATION", "android.permission.ACCESS_COARSE_LOCATION"),
            FieldPermissionModel.permissionNames(Capability.LOCATION, 35),
        )
    }

    // MARK: - 4. Precise vs approximate

    @Test
    fun locationPrecisionDistinguishesPreciseFromApproximate() {
        assertEquals(Precision.PRECISE, FieldPermissionModel.precision(fineGranted = true, coarseGranted = true))
        // Android 12+ "Approximate": COARSE only. A grant, but a reduced one — and it must say so.
        assertEquals(Precision.APPROXIMATE, FieldPermissionModel.precision(fineGranted = false, coarseGranted = true))
        assertEquals(Precision.NONE, FieldPermissionModel.precision(fineGranted = false, coarseGranted = false))
    }

    @Test
    fun approximateLocationIsStillAGrantInTheThreeStateModel() {
        val row = FieldPermissionModel.readinessRows(
            listOf(
                status(
                    Capability.LOCATION,
                    State.GRANTED,
                    precision = Precision.APPROXIMATE,
                ),
            ),
        ).single()
        assertEquals(State.GRANTED, row.state)
        assertEquals("Approximate only", row.detail)
        assertNotNull(row)
    }

    // MARK: - 5. Exactly one action

    @Test
    fun oneActionPerStateNeverBoth() {
        assertEquals(Action.NONE, FieldPermissionModel.actionFor(State.GRANTED, canAskAgain = true))
        assertEquals(Action.RETRY, FieldPermissionModel.actionFor(State.NOT_DETERMINED, canAskAgain = true))
        assertEquals(Action.RETRY, FieldPermissionModel.actionFor(State.DENIED, canAskAgain = true))
        // The OS will not show the dialog again: App Settings is the only honest route.
        assertEquals(Action.SETTINGS, FieldPermissionModel.actionFor(State.DENIED, canAskAgain = false))
    }

    @Test
    fun actionLabelsExistExactlyWhenThereIsAnAction() {
        assertEquals("", FieldPermissionModel.actionLabel(Action.NONE))
        assertTrue(FieldPermissionModel.actionLabel(Action.RETRY).isNotEmpty())
        assertTrue(FieldPermissionModel.actionLabel(Action.SETTINGS).isNotEmpty())
    }

    // MARK: - 6. The compact warning names the specific capability

    @Test
    fun noWarningWhenEverythingRequiredIsGranted() {
        val statuses = Capability.values().map { status(it, State.GRANTED) }
        assertNull(FieldPermissionModel.primaryWarning(statuses))
    }

    @Test
    fun theWarningNamesTheSpecificMissingCapability() {
        val statuses = listOf(
            status(Capability.BLUETOOTH_SCAN, State.GRANTED),
            status(Capability.BLUETOOTH_CONNECT, State.GRANTED),
            status(Capability.BLUETOOTH_ADVERTISE, State.DENIED, Action.RETRY),
        )
        val warning = FieldPermissionModel.primaryWarning(statuses)
        assertNotNull(warning)
        assertEquals(Capability.BLUETOOTH_ADVERTISE, warning!!.capability)
        // Names the capability in user terms, and says what stops working.
        assertTrue(warning.message.contains("Nearby devices"))
        assertTrue(warning.message.contains("find you", ignoreCase = true))
        assertEquals(Action.RETRY, warning.action)
        assertEquals("Allow", warning.actionLabel)
    }

    @Test
    fun scanOutranksConnectAndAdvertiseWhenSeveralAreMissing() {
        val statuses = listOf(
            status(Capability.BLUETOOTH_CONNECT, State.DENIED, Action.RETRY),
            status(Capability.BLUETOOTH_ADVERTISE, State.DENIED, Action.RETRY),
            status(Capability.BLUETOOTH_SCAN, State.DENIED, Action.RETRY),
        )
        assertEquals(Capability.BLUETOOTH_SCAN, FieldPermissionModel.primaryWarning(statuses)?.capability)
    }

    @Test
    fun optionalCapabilitiesNeverRaiseTheWarning() {
        val statuses = listOf(
            status(Capability.BLUETOOTH_SCAN, State.GRANTED),
            status(Capability.CAMERA, State.DENIED, Action.RETRY, required = false),
            status(Capability.NOTIFICATIONS, State.DENIED, Action.SETTINGS, required = false),
            status(Capability.ACTIVITY_RECOGNITION, State.NOT_DETERMINED, Action.RETRY, required = false),
        )
        // Camera/notifications/activity are missing, but none of them stops the radar: no banner noise.
        assertNull(FieldPermissionModel.primaryWarning(statuses))
    }

    @Test
    fun notDeterminedAlsoRaisesTheWarning() {
        // "Never asked" is exactly the silent-inert case: nothing on screen says why the radar is empty.
        val warning = FieldPermissionModel.primaryWarning(
            listOf(status(Capability.BLUETOOTH_SCAN, State.NOT_DETERMINED, Action.RETRY)),
        )
        assertNotNull(warning)
        assertEquals(Action.RETRY, warning!!.action)
        assertEquals("Allow", warning.actionLabel)
    }

    @Test
    fun aPermanentDenialOffersSettingsNotARetry() {
        val warning = FieldPermissionModel.primaryWarning(
            listOf(status(Capability.BLUETOOTH_SCAN, State.DENIED, Action.SETTINGS)),
        )
        assertNotNull(warning)
        assertEquals(Action.SETTINGS, warning!!.action)
        assertEquals("Open settings", warning.actionLabel)
    }

    @Test
    fun warningCopyStaysReleaseSafe() {
        val banned = listOf("HLL", "HyperLogLog", "dBm", "Ed25519", "LOG-v1", "STAGE_UPDATE", "URI", "UTF-8", "BLE", "peer", "RFC 8032", "org_keys", "linkup://")
        for (capability in Capability.values()) {
            // Labels and short labels are user-facing too: they must not leak engineering terms either.
            for (term in banned) {
                assertFalse(
                    "$capability label leaks the engineering term '$term'",
                    FieldPermissionModel.label(capability).contains(term),
                )
                assertFalse(
                    "$capability short label leaks the engineering term '$term'",
                    FieldPermissionModel.shortLabel(capability).contains(term),
                )
            }
            for (action in Action.values()) {
                val message = FieldPermissionModel.warningMessage(capability, action)
                assertTrue("$capability copy must not be empty", message.isNotEmpty())
                for (term in banned) {
                    assertFalse(
                        "$capability warning copy leaks the engineering term '$term': $message",
                        message.contains(term),
                    )
                }
            }
        }
    }

    // MARK: - 7. Is it actually producing samples?

    @Test
    fun blockedWhenThePermissionIsMissing() {
        assertEquals(
            Liveness.BLOCKED,
            FieldPermissionModel.liveness(State.DENIED, FieldPermissionModel.SensorSamples(0, null)),
        )
        assertEquals(
            Liveness.BLOCKED,
            FieldPermissionModel.liveness(State.NOT_DETERMINED, FieldPermissionModel.SensorSamples(5, 10L)),
        )
    }

    @Test
    fun grantedButSilentIsNoSamples() {
        assertEquals(Liveness.NO_SAMPLES, FieldPermissionModel.liveness(State.GRANTED, null))
        assertEquals(
            Liveness.NO_SAMPLES,
            FieldPermissionModel.liveness(State.GRANTED, FieldPermissionModel.SensorSamples.NONE),
        )
    }

    @Test
    fun freshSamplesAreLiveAndOldSamplesAreStale() {
        assertEquals(
            Liveness.LIVE,
            FieldPermissionModel.liveness(State.GRANTED, FieldPermissionModel.SensorSamples(3, 1_000L)),
        )
        // Boundary: exactly LIVE_WITHIN_MS still counts as live.
        assertEquals(
            Liveness.LIVE,
            FieldPermissionModel.liveness(
                State.GRANTED,
                FieldPermissionModel.SensorSamples(3, FieldPermissionModel.LIVE_WITHIN_MS),
            ),
        )
        assertEquals(
            Liveness.STALE,
            FieldPermissionModel.liveness(State.GRANTED, FieldPermissionModel.SensorSamples(3, 60_000L)),
        )
    }

    // MARK: - 8. The readiness panel

    @Test
    fun readinessRowsAreOrderedByPriorityAndCarryLiveEvidence() {
        val statuses = listOf(
            status(Capability.NOTIFICATIONS, State.GRANTED, required = false),
            status(Capability.BLUETOOTH_SCAN, State.GRANTED),
            status(Capability.LOCATION, State.GRANTED, precision = Precision.PRECISE),
        )
        val samples = mapOf(
            Capability.BLUETOOTH_SCAN to FieldPermissionModel.SensorSamples(sampleCount = 4, lastSampleAgeMs = 1_200L),
            Capability.LOCATION to FieldPermissionModel.SensorSamples(sampleCount = 1, lastSampleAgeMs = 40_000L),
        )
        val rows = FieldPermissionModel.readinessRows(statuses, samples)

        assertEquals(
            listOf(Capability.BLUETOOTH_SCAN, Capability.LOCATION, Capability.NOTIFICATIONS),
            rows.map { it.capability },
        )
        // Scan proves itself with real frames; Location with its precision, not a fake sample count.
        assertEquals("4 samples \u00B7 now", rows[0].detail)
        assertEquals(Liveness.LIVE, rows[0].liveness)
        assertEquals("Precise", rows[1].detail)
        assertEquals("Allowed", rows[2].detail)
    }

    @Test
    fun grantedButSilentRowSaysSo() {
        val row = FieldPermissionModel.readinessRows(
            listOf(status(Capability.BLUETOOTH_SCAN, State.GRANTED)),
            samples = emptyMap(),
        ).single()
        assertEquals(Liveness.NO_SAMPLES, row.liveness)
        assertEquals("No samples yet", row.detail)
    }

    @Test
    fun deniedRowShowsTheStateNotASampleCount() {
        val row = FieldPermissionModel.readinessRows(
            listOf(status(Capability.BLUETOOTH_SCAN, State.DENIED, Action.RETRY)),
        ).single()
        assertEquals(Liveness.BLOCKED, row.liveness)
        assertEquals("Denied", row.detail)
    }

    @Test
    fun notDeterminedRowIsDistinguishableFromDenied() {
        val rows = FieldPermissionModel.readinessRows(
            listOf(
                status(Capability.CAMERA, State.NOT_DETERMINED, required = false),
                status(Capability.NOTIFICATIONS, State.DENIED, required = false),
            ),
        )
        assertEquals("Not asked yet", rows[0].detail)
        assertEquals("Denied", rows[1].detail)
    }

    @Test
    fun activityRecognitionIsModelledButReportedAsUnused() {
        assertFalse(FieldPermissionModel.isRequestedByBuild(Capability.ACTIVITY_RECOGNITION))
        assertTrue(FieldPermissionModel.isRequestedByBuild(Capability.CAMERA))
        val row = FieldPermissionModel.readinessRows(
            listOf(status(Capability.ACTIVITY_RECOGNITION, State.NOT_DETERMINED, required = false)),
        ).single()
        assertEquals("Not used yet", row.detail)
    }

    @Test
    fun grantedCapabilitiesWithoutASampleStreamReadAsAllowedNotBroken() {
        // The regression this pins: a granted Notifications/Camera row used to fall through to the
        // sample column and claim "No samples yet" forever, inventing a fault that does not exist.
        for (capability in Capability.values()) {
            val hasStream = FieldPermissionModel.hasSampleStream(capability)
            assertEquals(
                "$capability sample-stream classification",
                capability == Capability.BLUETOOTH_SCAN || capability == Capability.LOCATION,
                hasStream,
            )
            if (hasStream || !FieldPermissionModel.isRequestedByBuild(capability)) continue
            val row = FieldPermissionModel.readinessRows(
                listOf(status(capability, State.GRANTED, required = false)),
            ).single()
            assertEquals("$capability must read as allowed", "Allowed", row.detail)
        }
    }

    @Test
    fun ageTextStaysShort() {
        assertEquals("no samples", FieldPermissionModel.ageText(null))
        assertEquals("now", FieldPermissionModel.ageText(1_000L))
        assertEquals("12 s ago", FieldPermissionModel.ageText(12_000L))
        assertEquals("3 min ago", FieldPermissionModel.ageText(180_000L))
    }
}
