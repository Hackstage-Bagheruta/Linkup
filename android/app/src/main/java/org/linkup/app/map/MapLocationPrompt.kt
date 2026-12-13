package org.linkup.app.map

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager

/**
 * MAP-LOC-PROMPT (`49679ac1`) — the map's **entire** location-permission surface, in one testable place.
 *
 * Device evidence (SM-A366B, PHONE-QA 20 checks): opening the Map fired the OS Location dialog because
 * `FestivalMapView.onStart()` called `requestLocationPermissionOnceOnOpen()`. PERMISSION-PARITY §1.4 requires
 * location to be asked **just in time, from the "Show my location" action only** — a map that asks on open is a
 * cold prompt for an optional feature (the festival map, stages and crowd levels work without it).
 *
 * So the contract is:
 * - [onMapOpened] never asks and never opens Settings (it is called from `onStart`/`onResume`);
 * - [onShowMyLocationTapped] is the only caller-initiated ask, and it picks exactly ONE action:
 *   [Action.REQUEST] while the OS can still show the dialog, [Action.OPEN_SETTINGS] once it cannot
 *   ("Don't ask again"), [Action.NONE] when the permission is already granted;
 * - [onResult] turns the OS answer into the next state: granted → locate, denied → the one-time dismissible
 *   notice ([shouldShowDeniedNotice]), permanent denial → Settings only.
 *
 * Everything here is Android-framework light (an `Activity` plus `checkSelfPermission`) so a Robolectric test
 * can drive the real object against a real `Activity` and read `ShadowActivity.lastRequestedPermission`.
 */
class MapLocationPrompt(
    /** True when either location permission is granted (`LocationPermissionCompat.hasAnyLocationPermission`). */
    private val hasPermission: () -> Boolean,
    /** True while `shouldShowRequestPermissionRationale(FINE)` is true, i.e. the OS will still ask. */
    private val canAskAgain: () -> Boolean,
    /** Fires the real OS dialog: `requestPermissions(FINE + COARSE)` on the host Activity. */
    private val request: () -> Unit,
    /** Opens App Settings for LinkUp (permanent denial: the dialog will not appear again). */
    private val openSettings: () -> Unit,
) {
    enum class Action {
        /** Nothing to do: granted, or no host Activity. */
        NONE,

        /** The OS dialog may be shown (user-initiated only). */
        REQUEST,

        /** The OS will not ask again: App Settings is the only route. */
        OPEN_SETTINGS,
    }

    /** True once the user-initiated ask happened in this map session (guards double taps, not the OS). */
    var requestedThisSession: Boolean = false
        private set

    /** True when the one-time denial notice has been shown in this map session. */
    var noticeShown: Boolean = false
        private set

    /**
     * Called from `FestivalMapView.onStart()` / `onResume()`. **Always [Action.NONE]**: opening the map is not
     * consent (PERMISSION-PARITY §1.4). Kept as a real function so the regression is testable, not just absent.
     */
    @Suppress("UNUSED_PARAMETER")
    fun onMapOpened(): Action = Action.NONE

    /** The "Show my location" button: the only place the OS dialog may appear. */
    fun onShowMyLocationTapped(): Action {
        if (hasPermission()) return Action.NONE
        val action = if (canAskAgain() || !requestedThisSession) Action.REQUEST else Action.OPEN_SETTINGS
        if (action == Action.REQUEST) {
            requestedThisSession = true
            request()
        } else {
            openSettings()
        }
        return action
    }

    /** The OS answer for [FestivalMapView.REQ_CODE_MAP_LOCATION]. */
    fun onResult(granted: Boolean): Action {
        if (granted) {
            requestedThisSession = false
            return Action.NONE
        }
        // Denied: explain once (dismissible notice), and only offer Settings when the OS stopped asking.
        return if (canAskAgain()) Action.NONE else Action.OPEN_SETTINGS
    }

    /**
     * The one-time, dismissible notice after a denial: shown once per app install (the caller persists
     * `alreadyShown`) and only while the permission is still missing. Never re-shown, never a dialog.
     */
    fun shouldShowDeniedNotice(alreadyShown: Boolean): Boolean {
        if (hasPermission() || alreadyShown) return false
        if (noticeShown) return false
        noticeShown = true
        return true
    }

    /**
     * Whether App Settings is the only remaining route (a permanent denial). Drives the single action label, so
     * the map never claims "Allow" while it is about to open Settings.
     */
    fun requiresSettingsOnly(): Boolean = !hasPermission() && !canAskAgain()

    companion object {
        /** Permissions asked for the map dot: FINE together with COARSE (Android 12+ ignores FINE alone). */
        val PERMISSIONS: Array<String> = arrayOf(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )

        fun hasAnyLocationPermission(context: Context): Boolean =
            PERMISSIONS.any { context.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

        fun canAskAgain(activity: Activity): Boolean =
            activity.shouldShowRequestPermissionRationale(Manifest.permission.ACCESS_FINE_LOCATION)

        /** Production wiring used by [FestivalMapView]. */
        fun forActivity(activity: Activity): MapLocationPrompt = MapLocationPrompt(
            hasPermission = { hasAnyLocationPermission(activity) },
            canAskAgain = { canAskAgain(activity) },
            request = {
                activity.requestPermissions(PERMISSIONS, FestivalMapView.REQ_CODE_MAP_LOCATION)
            },
            openSettings = {
                runCatching {
                    activity.startActivity(
                        android.content.Intent(
                            android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            android.net.Uri.fromParts("package", activity.packageName, null),
                        )
                    )
                }
            },
        )
    }
}
