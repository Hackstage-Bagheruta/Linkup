package org.linkup.app.signal

import kotlin.math.pow

/**
 * 1D Scalar Kalman Filter for BLE RSSI smoothing and log-distance estimation.
 * Exact Kotlin port of core/signal/kalman.mjs (Q=0.125, R=4.0, txPower=-59, n=2.2).
 * Pure, deterministic, zero ML.
 */
enum class ProximityBucket {
    IMMEDIATE,
    NEAR,
    FAR,
    OUT_OF_RANGE,
}

data class KalmanConfig(
    val processNoiseQ: Double = 0.125,
    val measurementNoiseR: Double = 4.0,
    val txPowerDbm: Double = -59.0,
    val pathLossExponent: Double = 2.2,
    val minDistanceM: Double = 0.1,
    val maxDistanceM: Double = 100.0,
    val minValidRssiDbm: Double = -127.0,
    val maxValidRssiDbm: Double = 20.0,
) {
    init {
        require(processNoiseQ.isFinite() && processNoiseQ >= 0.0) { "processNoiseQ must be finite and >= 0" }
        require(measurementNoiseR.isFinite() && measurementNoiseR > 0.0) { "measurementNoiseR must be finite and > 0" }
        require(pathLossExponent.isFinite() && pathLossExponent > 0.0) { "pathLossExponent must be finite and > 0" }
    }
}

data class KalmanEstimate(
    val filteredRssiDbm: Double,
    val distanceM: Double,
    val proximity: ProximityBucket,
    val covariance: Double,
    val kalmanGain: Double,
    val sampleCount: Int,
)

data class KalmanStateSnapshot(
    val filteredRssiDbm: Double,
    val distanceM: Double,
    val proximity: ProximityBucket,
    val covariance: Double,
    val sampleCount: Int,
)

object SignalKalman {
    val DEFAULT_CONFIG = KalmanConfig()

    fun rssiToDistanceMeters(
        rssiDbm: Double,
        config: KalmanConfig = DEFAULT_CONFIG,
    ): Double {
        require(rssiDbm.isFinite()) { "rssiDbm must be finite, got $rssiDbm" }
        require(config.pathLossExponent.isFinite() && config.pathLossExponent > 0.0) {
            "pathLossExponent must be > 0, got ${config.pathLossExponent}"
        }
        val exponent = (config.txPowerDbm - rssiDbm) / (10.0 * config.pathLossExponent)
        val raw = 10.0.pow(exponent)
        return when {
            raw < config.minDistanceM -> config.minDistanceM
            raw > config.maxDistanceM -> config.maxDistanceM
            else -> raw
        }
    }

    fun distanceToProximityBucket(distanceM: Double): ProximityBucket {
        require(distanceM.isFinite() && distanceM >= 0.0) { "distanceM must be finite and >= 0, got $distanceM" }
        return when {
            distanceM <= 2.0 -> ProximityBucket.IMMEDIATE
            distanceM <= 10.0 -> ProximityBucket.NEAR
            distanceM <= 30.0 -> ProximityBucket.FAR
            else -> ProximityBucket.OUT_OF_RANGE
        }
    }
}

class RssiKalmanFilter(
    val config: KalmanConfig = SignalKalman.DEFAULT_CONFIG,
) {
    private var x: Double? = null
    private var p: Double? = null
    private var sampleCount: Int = 0

    @Synchronized
    fun reset() {
        x = null
        p = null
        sampleCount = 0
    }

    @Synchronized
    fun update(rssiDbm: Double, dtSec: Double? = null): KalmanEstimate {
        require(
            rssiDbm.isFinite() &&
                rssiDbm >= config.minValidRssiDbm &&
                rssiDbm <= config.maxValidRssiDbm
        ) {
            "rssiDbm must be in [${config.minValidRssiDbm}, ${config.maxValidRssiDbm}], got $rssiDbm"
        }
        if (dtSec != null) {
            require(dtSec.isFinite() && dtSec > 0.0) { "dtSec must be null or finite > 0, got $dtSec" }
        }

        val k: Double
        val curX = x
        val curP = p
        if (curX == null || curP == null) {
            x = rssiDbm
            p = config.measurementNoiseR
            k = 1.0
        } else {
            val qEff = if (dtSec != null) config.processNoiseQ * dtSec else config.processNoiseQ
            val pPred = curP + qEff
            val s = pPred + config.measurementNoiseR
            k = pPred / s
            x = curX + k * (rssiDbm - curX)
            p = (1.0 - k) * pPred
        }

        sampleCount += 1
        val filtered = x!!
        val distanceM = SignalKalman.rssiToDistanceMeters(filtered, config)
        return KalmanEstimate(
            filteredRssiDbm = filtered,
            distanceM = distanceM,
            proximity = SignalKalman.distanceToProximityBucket(distanceM),
            covariance = p!!,
            kalmanGain = k,
            sampleCount = sampleCount,
        )
    }

    @Synchronized
    fun state(): KalmanStateSnapshot? {
        val curX = x ?: return null
        val distanceM = SignalKalman.rssiToDistanceMeters(curX, config)
        return KalmanStateSnapshot(
            filteredRssiDbm = curX,
            distanceM = distanceM,
            proximity = SignalKalman.distanceToProximityBucket(distanceM),
            covariance = p!!,
            sampleCount = sampleCount,
        )
    }
}
