package org.linkup.app.ui

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.GeomagneticField
import android.location.Location
import org.linkup.app.signal.CompassMath

/**
 * Hardware compass heading tracker feeding [CompassMath] circular smoothing (0..360 deg).
 * Uses TYPE_ROTATION_VECTOR with accelerometer + magnetometer fallback.
 *
 * RADAR-PRECISION F9 (5151407c): the sensors report MAGNETIC north, while every GPS bearing and the
 * radar are TRUE north, so the raw heading is corrected with the local magnetic declination
 * ([GeomagneticField]). In Bucharest that offset is about +6 deg; ignoring it rotated every arrow by
 * a constant error. The declination needs an own position; [start] seeds it from the last known fix
 * and callers refresh it with [updateReferenceLocation] when the shared location changes.
 */
class CompassSensorTracker(
    context: Context,
    private val onHeadingChanged: (headingDeg: Double) -> Unit,
    private val onSensorAccuracyChanged: (sensorAccuracy: Int) -> Unit = {},
) : SensorEventListener {
    private val appContext = context.applicationContext
    private val sensorManager = appContext.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val rotationSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    private val accelSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val magSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)

    private val rotMatrix = FloatArray(9)
    private val orientation = FloatArray(3)
    private var lastAccel: FloatArray? = null
    private var lastMag: FloatArray? = null
    private var smoothedHeading: Double? = null

    /** Magnetic declination (deg, east positive) for the current reference position. */
    @Volatile
    private var declinationDeg: Double = 0.0
    private var declinationLat: Double? = null
    private var declinationLon: Double? = null
    private var declinationAtMs: Long = 0L

    fun start() {
        // Seed the declination before the first heading so there is no magnetic-north window.
        lastKnownLocation()?.let { updateReferenceLocation(it) }
        if (rotationSensor != null) {
            sensorManager.registerListener(this, rotationSensor, SensorManager.SENSOR_DELAY_UI)
        } else {
            accelSensor?.let { sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
            magSensor?.let { sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
        }
    }

    fun stop() {
        sensorManager.unregisterListener(this)
    }

    /**
     * RADAR-PRECISION F9: refresh the magnetic declination for [location] (usually the shared own
     * fix). Cheap and throttled: recomputed only after ~500 m of movement or 10 minutes, so it is
     * safe to call on every radar tick.
     */
    fun updateReferenceLocation(location: Location?) {
        val loc = location ?: return
        val lat = loc.latitude
        val lon = loc.longitude
        if (!lat.isFinite() || !lon.isFinite() || lat !in -90.0..90.0 || lon !in -180.0..180.0) return
        val nowMs = System.currentTimeMillis()
        val prevLat = declinationLat
        val prevLon = declinationLon
        if (prevLat != null && prevLon != null &&
            kotlin.math.abs(lat - prevLat) < 0.005 &&
            kotlin.math.abs(lon - prevLon) < 0.005 &&
            nowMs - declinationAtMs < DECLINATION_MAX_AGE_MS
        ) {
            return
        }
        try {
            val field = GeomagneticField(
                lat.toFloat(),
                lon.toFloat(),
                if (loc.hasAltitude()) loc.altitude.toFloat() else 0f,
                nowMs,
            )
            if (field.declination.isFinite()) {
                declinationDeg = field.declination.toDouble()
                declinationLat = lat
                declinationLon = lon
                declinationAtMs = nowMs
            }
        } catch (_: Exception) {
            // No geomagnetic model available: keep magnetic north (previous value).
        }
    }

    override fun onSensorChanged(event: SensorEvent) {
        val magneticDeg: Double? = when (event.sensor.type) {
            Sensor.TYPE_ROTATION_VECTOR -> {
                SensorManager.getRotationMatrixFromVector(rotMatrix, event.values)
                SensorManager.getOrientation(rotMatrix, orientation)
                CompassMath.normalizeAngleDeg(Math.toDegrees(orientation[0].toDouble()))
            }
            Sensor.TYPE_ACCELEROMETER -> {
                lastAccel = event.values.copyOf()
                computeFromAccelMag()
            }
            Sensor.TYPE_MAGNETIC_FIELD -> {
                lastMag = event.values.copyOf()
                computeFromAccelMag()
            }
            else -> null
        }

        if (magneticDeg != null) {
            // F9: magnetic -> true north before smoothing, so the cone/arrow/GPS bearing share a frame.
            val rawDeg = CompassMath.normalizeAngleDeg(magneticDeg + declinationDeg)
            val prev = smoothedHeading
            val next = if (prev == null) rawDeg else CompassMath.circularEmaStepDeg(prev, rawDeg, 0.25)
            smoothedHeading = next
            onHeadingChanged(next)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        // RADAR-1: the radar cone widens when the compass is less accurate.
        when (sensor?.type) {
            Sensor.TYPE_ROTATION_VECTOR, Sensor.TYPE_MAGNETIC_FIELD -> onSensorAccuracyChanged(accuracy)
        }
    }

    private fun computeFromAccelMag(): Double? {
        val a = lastAccel ?: return null
        val m = lastMag ?: return null
        if (!SensorManager.getRotationMatrix(rotMatrix, null, a, m)) return null
        SensorManager.getOrientation(rotMatrix, orientation)
        return CompassMath.normalizeAngleDeg(Math.toDegrees(orientation[0].toDouble()))
    }

    @Suppress("MissingPermission")
    private fun lastKnownLocation(): Location? {
        if (appContext.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED &&
            appContext.checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return null
        }
        return try {
            val lm = appContext.getSystemService(Context.LOCATION_SERVICE) as? android.location.LocationManager
            lm?.let { manager ->
                val gps = manager.getLastKnownLocation(android.location.LocationManager.GPS_PROVIDER)
                val net = manager.getLastKnownLocation(android.location.LocationManager.NETWORK_PROVIDER)
                when {
                    gps == null -> net
                    net == null -> gps
                    gps.elapsedRealtimeNanos >= net.elapsedRealtimeNanos -> gps
                    else -> net
                }
            }
        } catch (_: SecurityException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    private companion object {
        const val DECLINATION_MAX_AGE_MS = 10L * 60L * 1000L
    }
}
