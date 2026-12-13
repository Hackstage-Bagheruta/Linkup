package org.linkup.app.ble

import android.Manifest
import android.app.Activity
import android.content.Context
import android.location.Location
import android.location.LocationManager
import android.os.Build
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.linkup.app.map.FestivalMapView
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * AUDIT-4 (5cc265ec) Robolectric regression tests:
 * (a) Map location permission request includes both ACCESS_FINE_LOCATION and ACCESS_COARSE_LOCATION.
 * (b) Service GPS stays OFF when sharing is OFF and neither Radar nor Map is open; starts/stops on toggle.
 * (c) Single shared LocationManager source feeds both Radar and Map with the exact same Location fix.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.UPSIDE_DOWN_CAKE])
class Audit4LocationPermissionAndGpsTest {

    @Test
    fun mapPermissionRequestIncludesFineAndCoarseOnAndroid12Plus() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()

        LocationPermissionCompat.requestMapLocationPermissions(activity, FestivalMapView.REQ_CODE_MAP_LOCATION)

        val req = shadowOf(activity).lastRequestedPermission
        assertEquals(FestivalMapView.REQ_CODE_MAP_LOCATION, req.requestCode)
        assertArrayEquals(
            arrayOf(
                Manifest.permission.ACCESS_FINE_LOCATION,
                Manifest.permission.ACCESS_COARSE_LOCATION,
            ),
            req.requestedPermissions,
        )
    }

    @Test
    fun gpsDoesNotStartWhenSharingOffAndRadarMapClosedAndStopsImmediatelyOnToggleOff() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )
        val lm = app.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val shadowLm = shadowOf(lm)
        shadowLm.setProviderEnabled(LocationManager.GPS_PROVIDER, true)

        val controller = SharedLocationController(app)

        // Default state: sharing=false, radarOpen=false, mapOpen=false -> GPS must NOT register
        controller.refresh()
        assertFalse(controller.isRegistered)
        assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())

        // Turn sharing ON -> registers GPS
        controller.setSharingEnabled(true)
        assertTrue(controller.isRegistered)
        assertEquals(1, shadowLm.requestLocationUpdateListeners.size)

        // Turn sharing OFF -> stops GPS immediately
        controller.setSharingEnabled(false)
        assertFalse(controller.isRegistered)
        assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())
    }

    @Test
    fun gpsGatesOnRadarAndMapOpenAndSharesSingleLocationSourceAcrossBoth() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )
        val lm = app.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val shadowLm = shadowOf(lm)
        shadowLm.setProviderEnabled(LocationManager.GPS_PROVIDER, true)

        val controller = SharedLocationController(app)
        val radarFixes = mutableListOf<Location>()
        val mapFixes = mutableListOf<Location>()
        controller.addListener { radarFixes.add(it) }
        controller.addListener { mapFixes.add(it) }

        // Open map -> starts a single LocationManager registration
        controller.setMapOpen(true)
        assertTrue(controller.isRegistered)
        assertEquals(1, shadowLm.requestLocationUpdateListeners.size)

        // Open radar too -> STILL only one LocationManager listener (single shared source)
        controller.setRadarOpen(true)
        assertEquals(1, shadowLm.requestLocationUpdateListeners.size)

        // Simulate GPS fix -> both radar & map receive the exact same Location instance
        val fix = Location(LocationManager.GPS_PROVIDER).apply {
            latitude = 43.96585
            longitude = 28.64305
            accuracy = 4.5f
            time = 1_797_113_800_000L
        }
        shadowLm.simulateLocation(fix)
        shadowOf(app.mainLooper).idle()

        assertEquals(1, radarFixes.size)
        assertEquals(1, mapFixes.size)
        assertSame(radarFixes.single(), mapFixes.single())
        assertEquals(43.96585, controller.lastLat!!, 1e-6)
        assertEquals(28.64305, controller.lastLon!!, 1e-6)

        // Close map while radar stays open -> stays active
        controller.setMapOpen(false)
        assertTrue(controller.isRegistered)

        // Close radar too (sharing is OFF) -> stops immediately
        controller.setRadarOpen(false)
        assertFalse(controller.isRegistered)
        assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())
    }

    @Test
    fun bleServiceGatesGpsOnSharingToggleAndSharesSingleSourceWithMap() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(
            Manifest.permission.ACCESS_FINE_LOCATION,
            Manifest.permission.ACCESS_COARSE_LOCATION,
        )
        val lm = app.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val shadowLm = shadowOf(lm)
        shadowLm.setProviderEnabled(LocationManager.GPS_PROVIDER, true)

        val svcController = Robolectric.buildService(LinkUpBleService::class.java).create()
        val service = svcController.get()
        try {
            // Default: sharing OFF, radar closed, map closed -> refresh must NOT start GPS
            service.refreshLocationUpdates()
            assertFalse(service.sharedLocation.isRegistered)
            assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())

            // Toggle sharing ON -> GPS registers
            service.setLocationSharingEnabled(true)
            assertTrue(service.sharedLocation.isRegistered)
            assertEquals(1, shadowLm.requestLocationUpdateListeners.size)

            // Toggle sharing OFF -> GPS stops immediately
            service.setLocationSharingEnabled(false)
            assertFalse(service.sharedLocation.isRegistered)
            assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())

            // Open map + radar -> single shared LocationManager registration
            val mapFixes = mutableListOf<Location>()
            service.sharedLocation.addListener { mapFixes.add(it) }
            service.setMapOpen(true)
            service.setRadarOpen(true)
            assertEquals(1, shadowLm.requestLocationUpdateListeners.size)

            val fix = Location(LocationManager.GPS_PROVIDER).apply {
                latitude = 43.96610
                longitude = 28.64290
                accuracy = 5.0f
                time = System.currentTimeMillis()
            }
            shadowLm.simulateLocation(fix)
            shadowOf(app.mainLooper).idle()

            assertEquals(1, mapFixes.size)
            val radarFix = service.ownRadarFix()
            assertEquals(43.96610, radarFix!!.lat, 1e-6)
            assertEquals(28.64290, radarFix.lon, 1e-6)
            assertEquals(radarFix.lat, mapFixes.single().latitude, 1e-6)
            assertEquals(radarFix.lon, mapFixes.single().longitude, 1e-6)

            // Close map + radar -> stops immediately
            service.setMapOpen(false)
            service.setRadarOpen(false)
            assertFalse(service.sharedLocation.isRegistered)
            assertTrue(shadowLm.requestLocationUpdateListeners.isEmpty())
        } finally {
            svcController.destroy()
        }
    }
}
