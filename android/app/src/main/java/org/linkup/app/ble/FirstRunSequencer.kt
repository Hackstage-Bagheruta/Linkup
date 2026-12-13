package org.linkup.app.ble

/**
 * P1 `11a6cd45` two-step first-run order, shared rule with iOS (`docs/research/permission-onboarding-audit.md`
 * §5):
 *
 * 1. **Username** (LOW-8) — zero OS permission prompts while this step is open.
 * 2. **Bluetooth explainer** — one focused card, primary "Enable Bluetooth" (this is the only OS dialog of the
 *    flow, plus Location on API 26-30 where the OS gates scan results on it) and secondary "Not now", which
 *    enters Limited Read-Only Mode without nagging.
 *
 * Everything optional — Camera, Map Location, Notifications — is requested **just in time from its own
 * feature** (Scan QR, "Show my location", the Announcements page), never during onboarding. That is why the
 * previous NOTIFICATIONS step (`NOTIF-1` ad6ae510) is gone from this sequence: the audit's §5.1 requires the
 * first run to contain no optional prompts, and its §6.4 trigger for notifications is the Announcements view.
 *
 * Pure and deterministic so the order is unit-testable without an Android `Context`.
 */
enum class FirstRunStep { USERNAME, BLUETOOTH, DONE }

object FirstRunSequencer {

    /**
     * @param hasUsername the stored display name is already chosen (LOW-8).
     * @param hasBluetoothPermissions [BlePermissions.hasAllBlePermissions] right now.
     * @param bluetoothRequestedThisSession the Step 2 card was already answered this session ("Enable" or
     *   "Not now"), so onboarding is finished either way and nothing re-prompts on return.
     */
    fun nextStep(
        hasUsername: Boolean,
        hasBluetoothPermissions: Boolean,
        bluetoothRequestedThisSession: Boolean,
    ): FirstRunStep {
        if (!hasUsername) return FirstRunStep.USERNAME
        if (hasBluetoothPermissions) return FirstRunStep.DONE
        if (bluetoothRequestedThisSession) return FirstRunStep.DONE
        return FirstRunStep.BLUETOOTH
    }
}
