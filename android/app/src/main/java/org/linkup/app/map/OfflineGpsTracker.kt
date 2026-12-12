package org.linkup.app.map

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.Looper

/**
 * FusedLocation-free GPS tracker using android.location.LocationManager only.
 * Works 100% in Airplane Mode (satellite GPS receiver requires no cellular/Wi-Fi/Play Services).
 * Gracefully no-ops if ACCESS_FINE_LOCATION is denied.
 */
class OfflineGpsTracker(
    private val context: Context,
    private val onLocation: (lon: Double, lat: Double) -> Unit,
) {
    private val locationManager: LocationManager? =
        context.getSystemService(Context.LOCATION_SERVICE) as? LocationManager

    private var started = false
    var lastLon: Double? = null
        private set
    var lastLat: Double? = null
        private set
    var lastFixTimeMs: Long? = null
        private set

    private val listener = object : LocationListener {
        override fun onLocationChanged(location: Location) {
            emit(location)
        }

        @Deprecated("Deprecated in Android API 29")
        override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
        override fun onProviderEnabled(provider: String) {}
        override fun onProviderDisabled(provider: String) {}
    }

    fun hasFineLocationPermission(): Boolean =
        context.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

    @SuppressLint("MissingPermission")
    fun start() {
        if (started || !hasFineLocationPermission()) return
        val lm = locationManager ?: return
        started = true

        // Emit cached GPS fix immediately if present
        runCatching {
            val cachedGps = lm.getLastKnownLocation(LocationManager.GPS_PROVIDER)
            val cachedPassive = lm.getLastKnownLocation(LocationManager.PASSIVE_PROVIDER)
            val best = when {
                cachedGps != null && cachedPassive != null ->
                    if (cachedGps.time >= cachedPassive.time) cachedGps else cachedPassive
                else -> cachedGps ?: cachedPassive
            }
            if (best != null) emit(best)
        }

        runCatching {
            if (lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) {
                lm.requestLocationUpdates(
                    LocationManager.GPS_PROVIDER,
                    2_000L,
                    1.5f,
                    listener,
                    Looper.getMainLooper(),
                )
            }
        }
        runCatching {
            if (lm.allProviders.contains(LocationManager.PASSIVE_PROVIDER)) {
                lm.requestLocationUpdates(
                    LocationManager.PASSIVE_PROVIDER,
                    5_000L,
                    3.0f,
                    listener,
                    Looper.getMainLooper(),
                )
            }
        }
    }

    fun stop() {
        if (!started) return
        started = false
        runCatching { locationManager?.removeUpdates(listener) }
    }

    private fun emit(loc: Location) {
        if (loc.longitude in -180.0..180.0 && loc.latitude in -90.0..90.0) {
            lastLon = loc.longitude
            lastLat = loc.latitude
            lastFixTimeMs = if (loc.time > 0L) loc.time else System.currentTimeMillis()
            onLocation(loc.longitude, loc.latitude)
        }
    }
}
