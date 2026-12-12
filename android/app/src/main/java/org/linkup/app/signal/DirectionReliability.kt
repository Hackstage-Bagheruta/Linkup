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
                // Validate EACH side: a negative or NaN accuracy on one phone must not be
                // hidden by a good value from the other side.
                val self = estimate.selfAccuracyM
                val peer = estimate.peerAccuracyM
                if (!self.isFinite() || !peer.isFinite() || self <= 0.0 || peer <= 0.0) {
                    false
                } else {
                    max(self, peer) * GPS_ACCURACY_FACTOR < estimate.distanceM
                }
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

    /**
     * RADAR-1b: unknown-direction friends still need a visible dot + name + "?".
     * Spread them evenly on their distance ring, starting at the bottom (90 deg, away
     * from the forward cone). Slot order is stable for a given list; it is NOT a bearing
     * and does not use the user id.
     */
    fun unknownDirectionSlotAngles(count: Int): List<Double> = when {
        count <= 0 -> emptyList()
        // Canvas angle 0 = right, +90 = down (y grows downward). One friend sits at the
        // bottom; two sit left/right; three or more are evenly spaced starting at left.
        count == 1 -> listOf(90.0)
        count == 2 -> listOf(180.0, 0.0)
        else -> {
            val step = 360.0 / count
            (0 until count).map { CompassMath.normalizeAngleDeg(180.0 + step * it) }
        }
    }
}
