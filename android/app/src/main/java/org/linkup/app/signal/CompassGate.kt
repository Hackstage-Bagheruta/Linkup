package org.linkup.app.signal

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin

/**
 * Compass gating (bearing window) and circular heading utilities for Friend Radar.
 * Exact Kotlin port of core/signal/compass.mjs (halfWindowDeg=22.5, hysteresisDeg=3.0).
 */
data class CompassGateConfig(
    val halfWindowDeg: Double = 22.5,
    val hysteresisDeg: Double = 3.0,
    val smoothingAlpha: Double? = null,
) {
    init {
        require(halfWindowDeg.isFinite() && halfWindowDeg > 0.0 && halfWindowDeg <= 180.0) {
            "halfWindowDeg must be in (0, 180]"
        }
        require(hysteresisDeg.isFinite() && hysteresisDeg >= 0.0 && halfWindowDeg + hysteresisDeg <= 180.0) {
            "hysteresisDeg must be >= 0 and halfWindowDeg + hysteresisDeg <= 180"
        }
        if (smoothingAlpha != null) {
            require(smoothingAlpha.isFinite() && smoothingAlpha > 0.0 && smoothingAlpha <= 1.0) {
                "smoothingAlpha must be null or in (0, 1]"
            }
        }
    }
}

data class BearingWindowResult(
    val inGate: Boolean,
    val signedErrorDeg: Double,
    val absErrorDeg: Double,
    val normalizedOffset: Double,
)

data class CompassGateEvaluation(
    val inGate: Boolean,
    val headingDeg: Double,
    val signedErrorDeg: Double,
    val absErrorDeg: Double,
    val normalizedOffset: Double,
)

object CompassMath {
    val DEFAULT_CONFIG = CompassGateConfig()

    fun normalizeAngleDeg(deg: Double): Double {
        require(deg.isFinite()) { "angle must be finite, got $deg" }
        val m = deg % 360.0
        return when {
            m < 0.0 -> m + 360.0
            m == 0.0 -> 0.0
            else -> m
        }
    }

    fun shortestSignedAngleDiffDeg(fromDeg: Double, toDeg: Double): Double {
        val a = normalizeAngleDeg(fromDeg)
        val b = normalizeAngleDeg(toDeg)
        var diff = b - a
        if (diff > 180.0) diff -= 360.0
        if (diff <= -180.0) diff += 360.0
        return if (diff == 0.0) 0.0 else diff
    }

    fun angularDistanceDeg(aDeg: Double, bDeg: Double): Double =
        abs(shortestSignedAngleDiffDeg(aDeg, bDeg))

    fun isWithinBearingWindow(
        headingDeg: Double,
        targetBearingDeg: Double,
        halfWindowDeg: Double = DEFAULT_CONFIG.halfWindowDeg,
    ): BearingWindowResult {
        require(halfWindowDeg.isFinite() && halfWindowDeg > 0.0 && halfWindowDeg <= 180.0) {
            "halfWindowDeg must be in (0, 180], got $halfWindowDeg"
        }
        val signedErrorDeg = shortestSignedAngleDiffDeg(headingDeg, targetBearingDeg)
        val absErrorDeg = abs(signedErrorDeg)
        val inGate = absErrorDeg <= halfWindowDeg
        val normalizedOffset = signedErrorDeg / halfWindowDeg
        return BearingWindowResult(inGate, signedErrorDeg, absErrorDeg, normalizedOffset)
    }

    fun circularEmaStepDeg(prevHeadingDeg: Double, newHeadingDeg: Double, alpha: Double): Double {
        require(alpha.isFinite() && alpha > 0.0 && alpha <= 1.0) { "alpha must be in (0, 1], got $alpha" }
        val prevRad = (normalizeAngleDeg(prevHeadingDeg) * PI) / 180.0
        val newRad = (normalizeAngleDeg(newHeadingDeg) * PI) / 180.0
        val sinAvg = (1.0 - alpha) * sin(prevRad) + alpha * sin(newRad)
        val cosAvg = (1.0 - alpha) * cos(prevRad) + alpha * cos(newRad)
        if (hypot(sinAvg, cosAvg) < 1e-12) {
            return normalizeAngleDeg(newHeadingDeg)
        }
        val angleDeg = (atan2(sinAvg, cosAvg) * 180.0) / PI
        return normalizeAngleDeg(angleDeg)
    }
}

class CompassGate(
    val config: CompassGateConfig = CompassMath.DEFAULT_CONFIG,
) {
    private var inGate: Boolean = false
    private var smoothedHeadingDeg: Double? = null

    @Synchronized
    fun reset() {
        inGate = false
        smoothedHeadingDeg = null
    }

    @Synchronized
    fun evaluate(headingDeg: Double, targetBearingDeg: Double): CompassGateEvaluation {
        val rawHeading = CompassMath.normalizeAngleDeg(headingDeg)
        val alpha = config.smoothingAlpha
        val effectiveHeading = if (alpha != null) {
            val prev = smoothedHeadingDeg
            if (prev == null) rawHeading else CompassMath.circularEmaStepDeg(prev, rawHeading, alpha)
        } else {
            rawHeading
        }
        smoothedHeadingDeg = effectiveHeading

        val signedErrorDeg = CompassMath.shortestSignedAngleDiffDeg(effectiveHeading, targetBearingDeg)
        val absErrorDeg = abs(signedErrorDeg)

        if (inGate) {
            if (absErrorDeg > config.halfWindowDeg + config.hysteresisDeg) {
                inGate = false
            }
        } else {
            if (absErrorDeg <= config.halfWindowDeg) {
                inGate = true
            }
        }

        return CompassGateEvaluation(
            inGate = inGate,
            headingDeg = effectiveHeading,
            signedErrorDeg = signedErrorDeg,
            absErrorDeg = absErrorDeg,
            normalizedOffset = signedErrorDeg / config.halfWindowDeg,
        )
    }
}
