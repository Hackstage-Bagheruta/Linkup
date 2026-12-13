package org.linkup.app.map

import android.Manifest
import android.app.Activity
import android.os.Build
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.File

/**
 * MAP-LOC-PROMPT (`49679ac1`) — the device-verified FAIL: opening the Map fired the OS Location dialog.
 *
 * Two layers:
 * - **Robolectric** (`ShadowActivity.lastRequestedPermission`) drives the *real* [MapLocationPrompt] against a
 *   real `Activity`: opening the map must request nothing, only the explicit "Show my location" tap may ask, and
 *   a permanent denial must never ask again (Settings is the only route).
 * - a **source guard** on `FestivalMapView.onStart()`: the ask was deleted from there, and this test keeps it
 *   deleted even if someone re-adds a helper call.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.UPSIDE_DOWN_CAKE])
class MapLocationPromptTest {

    private fun promptFor(
        activity: Activity,
        granted: Boolean = false,
        canAsk: Boolean = true,
        onRequest: () -> Unit = {},
        onSettings: () -> Unit = {},
    ) = MapLocationPrompt(
        hasPermission = { granted },
        canAskAgain = { canAsk },
        request = onRequest,
        openSettings = onSettings,
    )

    // MARK: - Opening the map asks nothing (the actual device bug)

    @Test
    fun openingTheMapRequestsNoPermissionAtAll() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val prompt = MapLocationPrompt.forActivity(activity)

        assertEquals("opening the map is not consent", MapLocationPrompt.Action.NONE, prompt.onMapOpened())
        assertNull(
            "the Map must not request any permission on open",
            shadowOf(activity).lastRequestedPermission,
        )
        // Idempotent: onStart/onResume may both run, still nothing.
        prompt.onMapOpened()
        assertNull(shadowOf(activity).lastRequestedPermission)
    }

    @Test
    fun festivalMapOnStartNeverCallsThePermissionRequester() {
        // Source guard: the device FAIL was `onStart()` -> requestLocationPermissionOnceOnOpen().
        val source = File("src/main/java/org/linkup/app/map/FestivalMapView.kt").readText()
        val onStart = source.substringAfter("fun onStart() {").substringBefore("\n    fun onResume()")
        assertTrue("onStart must assert the no-ask contract", onStart.contains("onMapOpened()"))
        assertFalse(
            "onStart must not request location (MAP-LOC-PROMPT 49679ac1)",
            onStart.contains("requestMapLocationPermissions") ||
                onStart.contains("requestLocationPermissionOnceOnOpen") ||
                onStart.contains("requestPermissions"),
        )
        // And the old open-time requester no longer exists anywhere in the view.
        assertFalse(
            "the open-time requester must be gone",
            source.contains("requestLocationPermissionOnceOnOpen"),
        )
    }

    // MARK: - The explicit tap is the only ask

    @Test
    fun showMyLocationTapRequestsFineAndCoarseExactlyOnce() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val prompt = MapLocationPrompt.forActivity(activity)

        assertEquals(MapLocationPrompt.Action.REQUEST, prompt.onShowMyLocationTapped())

        val req = shadowOf(activity).lastRequestedPermission
        assertEquals(FestivalMapView.REQ_CODE_MAP_LOCATION, req.requestCode)
        assertArrayEquals(
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
            req.requestedPermissions,
        )
        assertTrue(prompt.requestedThisSession)
    }

    @Test
    fun grantedLocationNeverRequestsAgain() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        var openedSettings = false
        var requests = 0
        val prompt = promptFor(
            activity,
            granted = true,
            onRequest = { requests++ },
            onSettings = { openedSettings = true },
        )

        assertEquals(MapLocationPrompt.Action.NONE, prompt.onShowMyLocationTapped())
        assertEquals(0, requests)
        assertFalse(openedSettings)
        assertFalse("granted -> no notice", prompt.shouldShowDeniedNotice(alreadyShown = false))
    }

    @Test
    fun permanentDenialOpensSettingsInsteadOfAskingAgain() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        var openedSettings = false
        var requests = 0
        val prompt = promptFor(
            activity,
            granted = false,
            canAsk = false,
            onRequest = { requests++ },
            onSettings = { openedSettings = true },
        )
        // First tap is still allowed to ask (the OS has not been asked yet this session)…
        assertEquals(MapLocationPrompt.Action.REQUEST, prompt.onShowMyLocationTapped())
        assertEquals(1, requests)
        // …afterwards, with the OS refusing to ask again, the only route is Settings — and it is ONE action.
        assertEquals(MapLocationPrompt.Action.OPEN_SETTINGS, prompt.onShowMyLocationTapped())
        assertTrue(openedSettings)
        assertEquals("no second OS dialog", 1, requests)
        assertTrue(prompt.requiresSettingsOnly())
    }

    // MARK: - Denial notice: once, dismissible, never a loop

    @Test
    fun deniedNoticeIsShownOnceAndOnlyWhileLocationIsMissing() {
        val prompt = promptFor(Robolectric.buildActivity(Activity::class.java).setup().get())

        assertTrue("first denial explains itself", prompt.shouldShowDeniedNotice(alreadyShown = false))
        assertFalse("never twice in a row", prompt.shouldShowDeniedNotice(alreadyShown = false))

        val fresh = promptFor(Robolectric.buildActivity(Activity::class.java).setup().get())
        assertFalse(
            "not again on a later launch once persisted",
            fresh.shouldShowDeniedNotice(alreadyShown = true),
        )

        val granted = promptFor(
            Robolectric.buildActivity(Activity::class.java).setup().get(),
            granted = true,
        )
        assertFalse("nothing to explain when granted", granted.shouldShowDeniedNotice(alreadyShown = false))
    }

    @Test
    fun denialResultRoutesToSettingsOnlyWhenTheOsStopsAsking() {
        val canStillAsk = promptFor(
            Robolectric.buildActivity(Activity::class.java).setup().get(),
            canAsk = true,
        )
        assertEquals(MapLocationPrompt.Action.NONE, canStillAsk.onResult(granted = false))

        val cannotAsk = promptFor(
            Robolectric.buildActivity(Activity::class.java).setup().get(),
            canAsk = false,
        )
        assertEquals(MapLocationPrompt.Action.OPEN_SETTINGS, cannotAsk.onResult(granted = false))

        val granted = promptFor(
            Robolectric.buildActivity(Activity::class.java).setup().get(),
            granted = true,
        )
        assertEquals(MapLocationPrompt.Action.NONE, granted.onResult(granted = true))
    }

    @Test
    fun noticeAndActionCopyComesFromReleaseWording() {
        assertEquals("Location is off for LinkUp", org.linkup.app.ui.ReleaseWording.MAP_LOCATION_NOTICE_TITLE)
        assertEquals(
            "The offline map, stages and crowd levels still work without your dot.",
            org.linkup.app.ui.ReleaseWording.MAP_LOCATION_NOTICE_BODY,
        )
        assertEquals("Dismiss", org.linkup.app.ui.ReleaseWording.MAP_LOCATION_DISMISS)
    }
}
