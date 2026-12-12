package org.linkup.app.ble

/**
 * NOTIF-1 (ad6ae510) first-run order, shared rule with iOS:
 * username (LOW-8) -> notifications explainer + POST_NOTIFICATIONS -> Bluetooth rationale/request -> done.
 *
 * Pure and deterministic so the order is unit-testable without an Android Context.
 * Each step only starts after the previous one finished (system prompt result or "Not now").
 */
enum class FirstRunStep { USERNAME, NOTIFICATIONS, BLUETOOTH, DONE }

object FirstRunSequencer {

    fun nextStep(
        hasUsername: Boolean,
        sdkInt: Int,
        isNotificationPermissionGranted: Boolean,
        notificationsAlreadyPrompted: Boolean,
        hasBluetoothPermissions: Boolean,
        bluetoothRequestedThisSession: Boolean,
    ): FirstRunStep {
        if (!hasUsername) return FirstRunStep.USERNAME
        if (NotificationPolicy.shouldPromptNotificationsAtLaunch(
                sdkInt = sdkInt,
                isPermissionGranted = isNotificationPermissionGranted,
                alreadyPrompted = notificationsAlreadyPrompted,
            )
        ) {
            return FirstRunStep.NOTIFICATIONS
        }
        if (!hasBluetoothPermissions && !bluetoothRequestedThisSession) return FirstRunStep.BLUETOOTH
        return FirstRunStep.DONE
    }
}
