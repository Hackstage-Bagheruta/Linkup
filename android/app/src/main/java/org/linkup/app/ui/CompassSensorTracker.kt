package org.linkup.app.ui

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import org.linkup.app.signal.CompassMath

/**
 * Hardware compass heading tracker feeding [CompassMath] circular smoothing (0..360 deg).
 * Uses TYPE_ROTATION_VECTOR with accelerometer + magnetometer fallback.
 */
class CompassSensorTracker(
    context: Context,
    private val onHeadingChanged: (headingDeg: Double) -> Unit,
    private val onSensorAccuracyChanged: (sensorAccuracy: Int) -> Unit = {},
) : SensorEventListener {
    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val rotationSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
    private val accelSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val magSensor: Sensor? = sensorManager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)

    private val rotMatrix = FloatArray(9)
    private val orientation = FloatArray(3)
    private var lastAccel: FloatArray? = null
    private var lastMag: FloatArray? = null
    private var smoothedHeading: Double? = null

    fun start() {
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

    override fun onSensorChanged(event: SensorEvent) {
        val rawDeg: Double? = when (event.sensor.type) {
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

        if (rawDeg != null) {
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
}
