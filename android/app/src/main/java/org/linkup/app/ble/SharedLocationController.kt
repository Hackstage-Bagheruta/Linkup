package org.linkup.app.ble

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Looper
import android.os.SystemClock
import java.util.concurrent.CopyOnWriteArrayList

/**
 * AUDIT-4 (5cc265ec): Android 12+ (targetSdk 35) requires requesting ACCESS_FINE_LOCATION and
 * ACCESS_COARSE_LOCATION together; requesting FINE alone is silently ignored by the OS.
 */
object LocationPermissionCompat {
    val MAP_LOCATION_PERMISSIONS: Array<String> = arrayOf(
        Manifest.permission.ACCESS_FINE_LOCATION,
        Manifest.permission.ACCESS_COARSE_LOCATION,
    )

    fun hasFineLocationPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

    fun hasCoarseLocationPermission(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED

    fun hasAnyLocationPermission(context: Context): Boolean =
        hasFineLocationPermission(context) || hasCoarseLocationPermission(context)

    fun requestMapLocationPermissions(activity: Activity, requestCode: Int) {
        activity.requestPermissions(MAP_LOCATION_PERMISSIONS, requestCode)
    }
}

/**
 * Pure policy deciding whether GPS/location updates should be active.
 * GPS runs ONLY while position sharing is ON, the Radar tab is open, or the Map view is open.
 */
object LocationUpdateGate {
    fun shouldRunLocationUpdates(
        sharingEnabled: Boolean,
        radarOpen: Boolean,
        mapOpen: Boolean,
    ): Boolean = sharingEnabled || radarOpen || mapOpen
}

/**
 * LOC-FAR (6db53ab1, LOC-FUSE §8): GPS, NETWORK and PASSIVE all feed one listener. A new fix replaces
 * the current one only if it is not older and at least as accurate, or the current one is older than
 * [Radar3.OWN_FIX_MAX_AGE_SEC] (relative to the new fix). Before this, the LAST arriving fix won, so a
 * coarse indoor NETWORK fix could replace a fresher, better GPS fix.
 */
object OwnFixSelection {
    fun shouldReplace(
        prevTimeMs: Long?,
        prevAccuracyM: Float?,
        newTimeMs: Long,
        newAccuracyM: Float?,
        maxAgeMs: Long = org.linkup.app.protocol.Radar3.OWN_FIX_MAX_AGE_SEC * 1000L,
    ): Boolean {
        if (prevTimeMs == null) return true
        if (newTimeMs < prevTimeMs) return false
        if (newTimeMs - prevTimeMs > maxAgeMs) return true
        if (prevAccuracyM == null || !prevAccuracyM.isFinite() || prevAccuracyM <= 0f) return true
        if (newAccuracyM == null || !newAccuracyM.isFinite() || newAccuracyM <= 0f) return false
        return newAccuracyM <= prevAccuracyM
    }
}

/**
 * Single shared Android LocationManager source owned by LinkUpBleService and shared by both
 * Radar (RADAR-3 LOC / stage geofence) and FestivalMapView (own blue dot + LOW-6 fresh fix).
 *
 * - Never runs GPS while sharing is OFF and neither Radar nor Map is open.
 * - Immediately calls `removeUpdates` as soon as sharing + radar + map are all inactive.
 */
class SharedLocationController(
    private val context: Context,
    private val onLog: (String) -> Unit = {},
) {
    private val listeners = CopyOnWriteArrayList<(Location) -> Unit>()

    @Volatile
    var lastLocation: Location? = null
        private set

    @Volatile
    var lastFixTimeMs: Long? = null
        private set

    @Volatile
    var isRegistered: Boolean = false
        private set

    private var sharingEnabled: Boolean = false
    private var radarOpen: Boolean = false
    private var mapOpen: Boolean = false

    private val locationListener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            acceptLocation(location)
        }

        @Deprecated("Deprecated in Android API 29")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
        override fun onProviderEnabled(provider: String) {}
        override fun onProviderDisabled(provider: String) {}
    }

    val lastLat: Double? get() = lastLocation?.latitude
    val lastLon: Double? get() = lastLocation?.longitude

    fun addListener(listener: (Location) -> Unit) {
        listeners.addIfAbsent(listener)
        lastLocation?.let { listener(it) }
    }

    fun removeListener(listener: (Location) -> Unit) {
        listeners.remove(listener)
    }

    @Synchronized
    fun setSharingEnabled(enabled: Boolean) {
        sharingEnabled = enabled
        reconcileLocked()
    }

    @Synchronized
    fun setRadarOpen(open: Boolean) {
        radarOpen = open
        reconcileLocked()
    }

    @Synchronized
    fun setMapOpen(open: Boolean) {
        mapOpen = open
        reconcileLocked()
    }

    /** Stops and re-evaluates provider registration (e.g. right after runtime permission grant). */
    @Synchronized
    fun refresh() {
        stopInternalLocked()
        reconcileLocked()
    }

    @Synchronized
    fun stopAll() {
        sharingEnabled = false
        radarOpen = false
        mapOpen = false
        stopInternalLocked()
    }

    @Synchronized
    fun shouldBeActive(): Boolean =
        LocationUpdateGate.shouldRunLocationUpdates(sharingEnabled, radarOpen, mapOpen)

    private fun reconcileLocked() {
        if (!shouldBeActive()) {
            stopInternalLocked()
            return
        }
        if (!isRegistered) {
            startInternalLocked()
        }
    }

    @SuppressLint("MissingPermission")
    private fun startInternalLocked() {
        if (isRegistered) return
        val fine = LocationPermissionCompat.hasFineLocationPermission(context)
        val coarse = LocationPermissionCompat.hasCoarseLocationPermission(context)
        if (!fine && !coarse) return
        try {
            val lm = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return
            val providers = listOfNotNull(
                if (fine && lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) LocationManager.GPS_PROVIDER else null,
                if (lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)) LocationManager.NETWORK_PROVIDER else null,
                if (lm.isProviderEnabled(LocationManager.PASSIVE_PROVIDER)) LocationManager.PASSIVE_PROVIDER else null,
            )
            var bestCached: Location? = lastLocation
            for (p in providers) {
                lm.getLastKnownLocation(p)?.let { loc ->
                    // F9: order by elapsedRealtimeNanos; wall clock can jump (NTP, timezone) and an
                    // older fix delivered late must not replace a newer one.
                    if (bestCached == null || isNewerFix(loc, bestCached!!)) {
                        bestCached = loc
                    }
                }
                val minTimeMs = if (p == LocationManager.PASSIVE_PROVIDER) 5_000L else 2_000L
                val minDistM = if (p == LocationManager.PASSIVE_PROVIDER) 3.0f else 0f
                lm.requestLocationUpdates(p, minTimeMs, minDistM, locationListener, Looper.getMainLooper())
                isRegistered = true
            }
            bestCached?.let { acceptLocation(it) }
        } catch (e: Exception) {
            onLog("Location updates skipped: ${e.message}")
        }
    }

    private fun stopInternalLocked() {
        if (!isRegistered) return
        try {
            val lm = context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            lm?.removeUpdates(locationListener)
        } catch (_: Exception) {
            // ignore
        } finally {
            isRegistered = false
        }
    }

    private fun acceptLocation(loc: Location) {
        if (loc.longitude !in -180.0..180.0 || loc.latitude !in -90.0..90.0) return
        val prev = lastLocation
        if (prev != null &&
            prev.time == loc.time &&
            prev.latitude == loc.latitude &&
            prev.longitude == loc.longitude &&
            prev.accuracy == loc.accuracy
        ) {
            return
        }
        if (prev != null && !OwnFixSelection.shouldReplace(
                prevTimeMs = prev.time,
                prevAccuracyM = if (prev.hasAccuracy()) prev.accuracy else null,
                newTimeMs = loc.time,
                newAccuracyM = if (loc.hasAccuracy()) loc.accuracy else null,
            )
        ) {
            return
        }
        // RADAR-PRECISION F9: on top of the LOC-FAR selection, order by elapsedRealtimeNanos and
        // never let a coarse NETWORK/PASSIVE fix overwrite a fresh precise GPS fix.
        if (!LocationFixPolicy.shouldAccept(
                previous = prev?.let { toFixSample(it) },
                next = toFixSample(loc),
            )
        ) {
            return
        }
        lastLocation = loc
        lastFixTimeMs = if (loc.time > 0L) loc.time else System.currentTimeMillis()
        for (l in listeners) {
            l(loc)
        }
    }

    private fun toFixSample(loc: Location): FixSample = FixSample(
        elapsedRealtimeNanos = fixElapsedNanos(loc),
        fromGps = loc.provider == LocationManager.GPS_PROVIDER,
        // A fix without accuracy is the worst possible quality, not a 0 m precise fix.
        accuracyM = if (loc.hasAccuracy()) loc.accuracy else Float.MAX_VALUE,
    )

    /** F9: `elapsedRealtimeNanos` is the only monotonic fix stamp; 0 for mocks -> process clock. */
    private fun fixElapsedNanos(loc: Location): Long =
        if (loc.elapsedRealtimeNanos > 0L) loc.elapsedRealtimeNanos else SystemClock.elapsedRealtimeNanos()

    private fun isNewerFix(candidate: Location, current: Location): Boolean {
        val a = fixElapsedNanos(candidate)
        val b = fixElapsedNanos(current)
        if (a != b) return a > b
        return candidate.time > current.time
    }
}
