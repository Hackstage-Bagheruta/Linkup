package org.linkup.app.signal

import java.util.Locale
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.pow
import kotlin.math.round

/**
 * CAL-2: Calibrated BLE RSSI pipeline constants in ONE place (docs/research/crowd-calibration.md
 * §1 points 4-5, §2.1, §7, §8). Exact parity with `core/signal/cal2_rssi.mjs`.
 *
 * Physical radio/crowd constants (`UNCALIBRATED_*`) are priors until fitted in CAL-4.
 */
object Cal2Calibration {
    /** Process noise Q in dB^2 per second (always multiplied by dtSec on both platforms). */
    const val PROCESS_NOISE_Q_PER_SEC: Double = 0.8

    /** Measurement noise R in dB^2 (sigma = 5 dB for body-shadowed 2.4 GHz BLE). */
    const val MEASUREMENT_NOISE_R: Double = 25.0

    /** Minimum dtSec clamp against duplicate/identical timestamps. */
    const val MIN_DT_SEC: Double = 0.05

    /** Asymmetric body/pocket prefilter: rolling 2 s 75th-percentile window before Kalman. */
    const val PREFILTER_WINDOW_SEC: Double = 2.0

    /** Proximity band thresholds on offset-corrected filtered RSSI (dBm) with 3 dB exit hysteresis. */
    const val VERY_CLOSE_ENTER_DBM: Double = -62.0
    const val NEARBY_ENTER_DBM: Double = -78.0
    const val HYSTERESIS_DB: Double = 3.0

    /** Seconds without an advert after which a peer transitions to OUT_OF_RANGE. */
    const val TIMEOUT_SEC: Double = 30.0

    /** UNCALIBRATED: per-platform reference RSSI at 1.0 m (fit in CAL-4). */
    const val UNCALIBRATED_TX_POWER_ANDROID_DBM: Double = -56.0
    const val UNCALIBRATED_TX_POWER_IOS_DBM: Double = -60.0

    /** UNCALIBRATED: receiver offset per platform in dB (0 until CAL-4). */
    const val UNCALIBRATED_RX_OFFSET_ANDROID_DBM: Double = 0.0
    const val UNCALIBRATED_RX_OFFSET_IOS_DBM: Double = 0.0

    /** Short-range path-loss exponent (d <= BREAKPOINT_DISTANCE_M). */
    const val PATH_LOSS_SHORT_N: Double = 2.0

    /** UNCALIBRATED: far-band crowd path-loss exponent (continuous two-slope above BREAKPOINT_DISTANCE_M). */
    const val UNCALIBRATED_PATH_LOSS_CROWD_N: Double = 2.7

    /** Breakpoint distance (meters) where the continuous two-slope model switches from short to crowd exponent. */
    const val BREAKPOINT_DISTANCE_M: Double = 1.0

    const val MIN_VALID_RSSI_DBM: Double = -127.0
    const val MAX_VALID_RSSI_DBM: Double = 20.0

    /** RADAR-CAL-1 (91bddc30 Part A): per-platform reference TX power at 1 m. */
    fun txPowerForPlatform(peerPlatform: String?): Double =
        if (peerPlatform?.trim()?.equals("ios", ignoreCase = true) == true) {
            UNCALIBRATED_TX_POWER_IOS_DBM
        } else {
            UNCALIBRATED_TX_POWER_ANDROID_DBM
        }

    /**
     * RADAR-CAL-1 (91bddc30 Part A): continuous, strictly monotonic two-slope log-distance estimator.
     * Exact parity with `core/signal/cal2_rssi.mjs#rssiToCal2DistanceMeters`.
     */
    fun rssiToDistanceMeters(
        filteredRssiDbm: Double,
        txPowerDbm: Double = UNCALIBRATED_TX_POWER_ANDROID_DBM,
    ): Double {
        val deltaBp = 10.0 * PATH_LOSS_SHORT_N * log10(BREAKPOINT_DISTANCE_M)
        val rssiAtBp = txPowerDbm - deltaBp
        return if (filteredRssiDbm >= rssiAtBp) {
            SignalKalman.rssiToDistanceMeters(
                filteredRssiDbm,
                KalmanConfig(txPowerDbm = txPowerDbm, pathLossExponent = PATH_LOSS_SHORT_N),
            )
        } else {
            BREAKPOINT_DISTANCE_M * 10.0.pow((rssiAtBp - filteredRssiDbm) / (10.0 * UNCALIBRATED_PATH_LOSS_CROWD_N))
        }
    }
}

/**
 * Rolling 2-second 75th-percentile prefilter absorbing transient negative body/pocket dips.
 * Exact parity with `core/signal/cal2_rssi.mjs#RssiP75Prefilter`.
 */
class RssiP75Prefilter(
    private val windowSec: Double = Cal2Calibration.PREFILTER_WINDOW_SEC,
) {
    private data class Sample(val tSec: Double, val rssiDbm: Double)

    private val samples = ArrayList<Sample>()

    fun reset() {
        samples.clear()
    }

    fun push(rssiDbm: Double, tSec: Double): Double {
        val cutoff = tSec - windowSec
        val it = samples.iterator()
        while (it.hasNext()) {
            val s = it.next()
            if (s.tSec < cutoff || s.tSec > tSec) it.remove()
        }
        samples.add(Sample(tSec, rssiDbm))
        val sorted = samples.map { it.rssiDbm }.sorted()
        return p75OfSorted(sorted)
    }

    companion object {
        /** Nearest-rank 75th percentile: `idx = (3 * n - 1) / 4`. */
        fun p75OfSorted(sortedAsc: List<Double>): Double {
            require(sortedAsc.isNotEmpty()) { "p75OfSorted requires at least 1 sample" }
            val idx = (3 * sortedAsc.size - 1) / 4
            return sortedAsc[idx]
        }
    }
}

object RssiBandClassifier {
    /**
     * Maps offset-corrected filtered RSSI to [ProximityBucket] with 3 dB exit hysteresis:
     * - Initial (OUT_OF_RANGE): >= -62 IMMEDIATE, >= -78 NEAR, else FAR.
     * - IMMEDIATE: exits downward only below -65 (-62 - 3).
     * - NEAR: promotes to IMMEDIATE at >= -62, exits downward to FAR only below -81 (-78 - 3).
     * - FAR: promotes to NEAR at >= -78 (or IMMEDIATE at >= -62).
     */
    fun classify(
        filteredRssiDbm: Double,
        currentBand: ProximityBucket = ProximityBucket.OUT_OF_RANGE,
    ): ProximityBucket {
        val vcEnter = Cal2Calibration.VERY_CLOSE_ENTER_DBM
        val vcExit = vcEnter - Cal2Calibration.HYSTERESIS_DB // -65.0
        val nearEnter = Cal2Calibration.NEARBY_ENTER_DBM
        val nearExit = nearEnter - Cal2Calibration.HYSTERESIS_DB // -81.0

        return when (currentBand) {
            ProximityBucket.IMMEDIATE -> when {
                filteredRssiDbm >= vcExit -> ProximityBucket.IMMEDIATE
                filteredRssiDbm >= nearExit -> ProximityBucket.NEAR
                else -> ProximityBucket.FAR
            }
            ProximityBucket.NEAR -> when {
                filteredRssiDbm >= vcEnter -> ProximityBucket.IMMEDIATE
                filteredRssiDbm >= nearExit -> ProximityBucket.NEAR
                else -> ProximityBucket.FAR
            }
            ProximityBucket.FAR, ProximityBucket.OUT_OF_RANGE -> when {
                filteredRssiDbm >= vcEnter -> ProximityBucket.IMMEDIATE
                filteredRssiDbm >= nearEnter -> ProximityBucket.NEAR
                else -> ProximityBucket.FAR
            }
        }
    }

    fun bandWord(band: ProximityBucket): String = when (band) {
        ProximityBucket.IMMEDIATE -> "Very close"
        ProximityBucket.NEAR -> "Nearby"
        ProximityBucket.FAR -> "Far"
        ProximityBucket.OUT_OF_RANGE -> "Not nearby"
    }

    /** Hides meters everywhere except IMMEDIATE ("Very close"). */
    fun formatDisplay(band: ProximityBucket, distanceM: Double): String {
        val word = bandWord(band)
        if (band != ProximityBucket.IMMEDIATE) return word
        // JS Math.round(distanceM * 2) / 2 -> half-up rounding to nearest 0.5 m, floor 0.5 m
        val halfSteps = floor(distanceM * 2.0 + 0.5)
        val rounded = max(0.5, halfSteps / 2.0)
        val num = if (rounded == round(rounded) && rounded % 1.0 == 0.0) {
            rounded.toInt().toString()
        } else {
            String.format(Locale.US, "%.1f", rounded)
        }
        return "$word \u00B7 About $num m"
    }

    /** Maps a peer's band + filtered RSSI onto radar ring radii (Very close 0.33 / Nearby 0.66 / Far 1.0). */
    fun radarRingFraction(band: ProximityBucket, filteredRssiDbm: Double): Double = when (band) {
        ProximityBucket.IMMEDIATE -> {
            // [-50 .. -65] -> [0.12 .. 0.31]
            val norm = ((-50.0 - filteredRssiDbm) / 15.0).coerceIn(0.0, 1.0)
            0.12 + norm * 0.19
        }
        ProximityBucket.NEAR -> {
            // [-62 .. -81] -> [0.38 .. 0.63]
            val norm = ((-62.0 - filteredRssiDbm) / 19.0).coerceIn(0.0, 1.0)
            0.38 + norm * 0.25
        }
        ProximityBucket.FAR -> {
            // [-78 .. -100] -> [0.71 .. 0.94]
            val norm = ((-78.0 - filteredRssiDbm) / 22.0).coerceIn(0.0, 1.0)
            0.71 + norm * 0.23
        }
        ProximityBucket.OUT_OF_RANGE -> 0.96
    }
}

data class Cal2RssiEstimate(
    val prefilteredRssiDbm: Double,
    val filteredRssiDbm: Double,
    val band: ProximityBucket,
    val displayText: String,
    val distanceM: Double,
    val covariance: Double,
)

/**
 * Full per-peer CAL-2 RSSI tracker: rx offset -> 2 s p75 prefilter -> dtSec Kalman (Q=0.8, R=25)
 * -> 3 dB hysteresis band classifier + 30 s staleness timeout.
 * Exact parity with `core/signal/cal2_rssi.mjs#Cal2RssiTracker`.
 */
class Cal2RssiTracker(
    private val txPowerDbm: Double = Cal2Calibration.UNCALIBRATED_TX_POWER_ANDROID_DBM,
    private val rxOffsetDbm: Double = Cal2Calibration.UNCALIBRATED_RX_OFFSET_ANDROID_DBM,
    private val processNoiseQPerSec: Double = Cal2Calibration.PROCESS_NOISE_Q_PER_SEC,
    private val measurementNoiseR: Double = Cal2Calibration.MEASUREMENT_NOISE_R,
    private val prefilterWindowSec: Double = Cal2Calibration.PREFILTER_WINDOW_SEC,
    private val timeoutSec: Double = Cal2Calibration.TIMEOUT_SEC,
) {
    private val prefilter = RssiP75Prefilter(prefilterWindowSec)
    private val kalman = RssiKalmanFilter(
        KalmanConfig(
            processNoiseQ = processNoiseQPerSec,
            measurementNoiseR = measurementNoiseR,
            txPowerDbm = txPowerDbm,
            pathLossExponent = Cal2Calibration.PATH_LOSS_SHORT_N,
        ),
    )
    private var lastSeenSec: Double? = null
    private var currentBand: ProximityBucket = ProximityBucket.OUT_OF_RANGE
    private var lastFilteredRssi: Double? = null
    private var lastDistanceM: Double = 100.0

    @Synchronized
    fun reset() {
        prefilter.reset()
        kalman.reset()
        lastSeenSec = null
        currentBand = ProximityBucket.OUT_OF_RANGE
        lastFilteredRssi = null
        lastDistanceM = 100.0
    }

    @Synchronized
    fun update(rawRssiDbm: Double, tSec: Double): Cal2RssiEstimate {
        val clamped = (rawRssiDbm + rxOffsetDbm).coerceIn(
            Cal2Calibration.MIN_VALID_RSSI_DBM,
            Cal2Calibration.MAX_VALID_RSSI_DBM,
        )
        val prevSeen = lastSeenSec
        if (prevSeen != null && (tSec - prevSeen) > timeoutSec) {
            prefilter.reset()
            kalman.reset()
            currentBand = ProximityBucket.OUT_OF_RANGE
        }

        val p75Rssi = prefilter.push(clamped, tSec)
        val hasPrior = kalman.state() != null
        val dtSec: Double? = when {
            prevSeen != null && tSec > prevSeen -> max(Cal2Calibration.MIN_DT_SEC, tSec - prevSeen)
            hasPrior -> Cal2Calibration.MIN_DT_SEC
            else -> null
        }

        val est = kalman.update(p75Rssi, dtSec)
        lastSeenSec = tSec
        lastFilteredRssi = est.filteredRssiDbm
        currentBand = RssiBandClassifier.classify(est.filteredRssiDbm, currentBand)

        val distanceM = Cal2Calibration.rssiToDistanceMeters(
            filteredRssiDbm = est.filteredRssiDbm,
            txPowerDbm = txPowerDbm,
        )
        lastDistanceM = distanceM

        return Cal2RssiEstimate(
            prefilteredRssiDbm = p75Rssi,
            filteredRssiDbm = est.filteredRssiDbm,
            band = currentBand,
            displayText = RssiBandClassifier.formatDisplay(currentBand, distanceM),
            distanceM = distanceM,
            covariance = est.covariance,
        )
    }

    @Synchronized
    fun bandAt(nowSec: Double): ProximityBucket {
        val seen = lastSeenSec ?: return ProximityBucket.OUT_OF_RANGE
        if ((nowSec - seen) > timeoutSec) {
            currentBand = ProximityBucket.OUT_OF_RANGE
            return ProximityBucket.OUT_OF_RANGE
        }
        return currentBand
    }

    @Synchronized
    fun filteredRssiDbm(): Double? = lastFilteredRssi

    @Synchronized
    fun distanceMeters(): Double = lastDistanceM

    @Synchronized
    fun displayTextAt(nowSec: Double): String =
        RssiBandClassifier.formatDisplay(bandAt(nowSec), lastDistanceM)
}
