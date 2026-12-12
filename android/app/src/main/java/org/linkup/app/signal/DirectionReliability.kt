package org.linkup.app.signal

import kotlin.math.max

/**
 * RADAR-1: honest direction policy.
 *
 * A bearing is only drawn when the source can actually support it. UWB is good enough;
 * GPS is only good enough when both phones' horizontal accuracy is much smaller than the
 * distance between them (accuracy * 2 < distance). Everything else is "direction unknown".
 * There is NO fallback azimuth from the user id — that would be an invented direction.
 */
enum class DirectionSource {
    UWB,
    GPS,
}

data class DirectionEstimate(
    val bearingDeg: Double,
    val source: DirectionSource,
    val selfAccuracyM: Double,
    val peerAccuracyM: Double,
    val distanceM: Double,
)

object DirectionReliability {
    const val GPS_ACCURACY_FACTOR = 2.0

    fun isReliable(estimate: DirectionEstimate): Boolean {
        if (!estimate.bearingDeg.isFinite()) return false
        if (!estimate.distanceM.isFinite() || estimate.distanceM <= 0.0) return false
        return when (estimate.source) {
            DirectionSource.UWB -> true
            DirectionSource.GPS -> {
                val accuracy = max(estimate.selfAccuracyM, estimate.peerAccuracyM)
                accuracy.isFinite() &&
                    accuracy >= 0.0 &&
                    accuracy * GPS_ACCURACY_FACTOR < estimate.distanceM
            }
        }
    }
}

/** RADAR-1: how wide the "Me" heading cone is for a given sensor accuracy. */
object CompassAccuracy {
    // Values match android.hardware.SensorManager.SENSOR_STATUS_ACCURACY_*.
    const val HIGH = 3
    const val MEDIUM = 2
    const val LOW = 1
    const val UNRELIABLE = 0

    fun coneHalfAngleDeg(sensorAccuracy: Int): Double = when (sensorAccuracy) {
        HIGH -> 10.0
        MEDIUM -> 20.0
        LOW -> 35.0
        else -> 60.0
    }
}

/** RADAR-1: the bearing to draw, relative to the current radar orientation. */
object RadarHeading {
    fun relativeBearingDeg(
        bearingDeg: Double,
        headingDeg: Double,
        headingUp: Boolean,
    ): Double = if (headingUp) {
        CompassMath.shortestSignedAngleDiffDeg(headingDeg, bearingDeg)
    } else {
        CompassMath.normalizeAngleDeg(bearingDeg)
    }
}
