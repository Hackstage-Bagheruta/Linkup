package org.linkup.app.ble

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build

/**
 * FIELD-PERMISSION-AUDIT (Android half): the thin, `Context`-aware adapter between the device and the
 * pure [FieldPermissionModel].
 *
 * This file is the only place that reads `checkSelfPermission` / `shouldShowRequestPermissionRationale`
 * for the field-readiness surface; everything the UI decides is decided by the pure model, so the
 * decisions stay JVM-testable without a device (`FieldPermissionModelTest`).
 *
 * "Asked before" is the one fact Android does **not** answer: `PackageManager` knows granted/denied and
 * `shouldShowRequestPermissionRationale` tells us whether the OS would still show the dialog, but a
 * permission that was permanently denied ("Don't ask again") looks exactly like one that was never
 * requested. That is why [markAsked] persists a per-capability flag at the moment we fire the dialog —
 * without it the panel could not tell [FieldPermissionModel.State.NOT_DETERMINED] from
 * [FieldPermissionModel.State.DENIED], which is the whole point of the three-state model.
 */
object FieldReadinessReader {

    private const val PREFS_NAME = "linkup_field_readiness_prefs"
    private const val KEY_ASKED_PREFIX = "asked_"

    /** Capabilities whose absence raises the compact warning; the rest are shown but stay optional. */
    fun isRequired(capability: FieldPermissionModel.Capability): Boolean =
        when (capability) {
            FieldPermissionModel.Capability.BLUETOOTH_SCAN,
            FieldPermissionModel.Capability.BLUETOOTH_ADVERTISE,
            FieldPermissionModel.Capability.BLUETOOTH_CONNECT,
            // Location is required because it is the scan gate on API 26-30 and the only source of
            // distance/direction on every API level. It never blocks the app.
            FieldPermissionModel.Capability.LOCATION,
            -> true

            // Camera has a working alternative (show your own code, paste a link), Notifications is
            // "optional by design" since 8d8abc0c, and Activity recognition has no consumer yet.
            FieldPermissionModel.Capability.CAMERA,
            FieldPermissionModel.Capability.NOTIFICATIONS,
            FieldPermissionModel.Capability.ACTIVITY_RECOGNITION,
            -> false
        }

    /** True when the OS reports the grant. Install-time permissions read as granted. */
    fun isGranted(
        context: Context,
        capability: FieldPermissionModel.Capability,
        sdkInt: Int = Build.VERSION.SDK_INT,
    ): Boolean {
        if (!FieldPermissionModel.isRuntimeOn(capability, sdkInt)) return true
        if (capability == FieldPermissionModel.Capability.LOCATION) {
            // Android 12+ lets the user grant "Approximate" (COARSE only): still a usable grant, and
            // the model reports the reduced precision separately.
            return LocationPermissionCompat.hasAnyLocationPermission(context)
        }
        val names = FieldPermissionModel.permissionNames(capability, sdkInt)
        return names.isNotEmpty() && names.all {
            context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED
        }
    }

    /** Records that the OS dialog was shown for [capability] (see the class KDoc). */
    fun markAsked(context: Context, capability: FieldPermissionModel.Capability) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_ASKED_PREFIX + capability.name, true)
            .apply()
    }

    fun hasAsked(context: Context, capability: FieldPermissionModel.Capability): Boolean =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(KEY_ASKED_PREFIX + capability.name, false)

    /**
     * The full three-state snapshot for every capability.
     *
     * @param shouldShowRationale `Activity.shouldShowRequestPermissionRationale`, injectable so a test
     *   can drive the permanent-denial case.
     */
    fun statuses(
        context: Context,
        shouldShowRationale: (String) -> Boolean,
        askedBefore: (FieldPermissionModel.Capability) -> Boolean = { hasAsked(context, it) },
        sdkInt: Int = Build.VERSION.SDK_INT,
    ): List<FieldPermissionModel.CapabilityStatus> =
        FieldPermissionModel.Capability.values().map { capability ->
            val granted = isGranted(context, capability, sdkInt)
            val names = FieldPermissionModel.permissionNames(capability, sdkInt)
            val rationale = names.any { shouldShowRationale(it) }
            val asked = askedBefore(capability) || rationale
            val state = FieldPermissionModel.stateFor(capability, sdkInt, granted, asked)
            FieldPermissionModel.CapabilityStatus(
                capability = capability,
                state = state,
                action = FieldPermissionModel.actionFor(state, canAskAgain = !asked || rationale),
                precision = if (capability == FieldPermissionModel.Capability.LOCATION) {
                    FieldPermissionModel.precision(
                        fineGranted = LocationPermissionCompat.hasFineLocationPermission(context),
                        coarseGranted = LocationPermissionCompat.hasCoarseLocationPermission(context),
                    )
                } else {
                    FieldPermissionModel.Precision.NONE
                },
                required = isRequired(capability),
            )
        }
}
