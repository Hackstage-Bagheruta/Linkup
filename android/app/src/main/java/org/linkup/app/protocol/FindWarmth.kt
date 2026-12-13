package org.linkup.app.protocol

import kotlin.math.max

/**
 * FIND-WARMTH (d4b9c76f) Android port of `core/radar/warmth.mjs`.
 *
 * Why the Find screen is "Very hot / Hot / Warm / Cool / Cold": this is a LEVEL BY DISTANCE, never
 * an RSSI trend. The main state comes from the best distance estimate available; RSSI only feeds
 * the small secondary [Trend] arrow. Raw RSSI is noisy and must not flip the headline state.
 *
 * Contract (mirrors the shared vectors in `core/radar/traces/warmth_vectors.json`):
 *
 * 1. **Best distance** ([findDistanceM]): UWB, else a GPS/fused distance that is larger than its
 *    halo, else the CAL-2 RSSI distance, else the GPS distance (inside its halo). The caller feeds
 *    that value to [update].
 * 2. **Nominal levels**: VERY_HOT `<= 2 m`, HOT `(2, 10]`, WARM `(10, 20]`, COOL `(20, 50]`,
 *    COLD `> 50 m`.
 * 3. **One-sided hysteresis**: going HOTTER happens at the nominal boundary (`d <= b`); going
 *    COLDER needs `d > b + h`, with `h = 1 m` at the 2 m and 10 m boundaries and `h = 3 m` at the
 *    20 m and 50 m boundaries. So, from VERY_HOT, HOT starts above 3 m; from HOT, VERY_HOT returns
 *    at 2 m. This is the core contract (`warmthLevel`), not a symmetric dead-band.
 * 4. **2 s median** of the distance samples with age in `[0, 2] s` (even count: mean of the two
 *    middle values). Samples older than the window and samples from the future are dropped. The
 *    median — not the raw sample — drives the level and is reported as [WarmthState.distanceM].
 * 5. **Trend** is only a secondary arrow. It compares the newest RSSI sample with the newest sample
 *    that is at least 4 s older; a change of at least 3 dB is CLOSER/FARTHER, otherwise NONE.
 *    RSSI samples older than 10 s are pruned. No arrow is produced during the first 6 s
 *    (inclusive) of a Find session: `now - startedAt > 6`. `startedAt` is the `now` of the
 *    session's first step; [reset] starts a new session, restarting the warm-up and making the
 *    first post-restart level `changed = false`.
 * 6. **Null / insufficient distance**: a non-finite median keeps the previous level. Before any
 *    level exists the level is `null` (the UI shows "no estimate"), not COLD. [WarmthState.changed]
 *    is true only when the new level differs from the previous non-null level (one haptic per
 *    change).
 *
 * Android-only presentation: [hapticFor] maps a level to a vibration duration (ms). The core model
 * has no haptic vector; this mapping is the phone's feedback choice and does not affect the level.
 *
 * No Android imports; not thread-safe, drive it from one thread.
 */
class FindWarmth(private val medianWindowSec: Double = MEDIAN_WINDOW_SEC) {

    init {
        require(medianWindowSec.isFinite() && medianWindowSec >= 0.0) {
            "medianWindowSec must be finite and >= 0 (got $medianWindowSec)"
        }
    }

    private val samples = ArrayList<WarmthDistanceSample>()
    private val rssiSamples = ArrayList<WarmthRssiSample>()

    private var lastLevel: WarmthLevel? = null
    private var startedAtSec: Double? = null

    /**
     * One Find step. [nowSec] is a monotonic local clock in seconds; [distanceM] is the best
     * distance estimate in metres ([findDistanceM]); [rssiDbm] is optional and must already be the
     * Kalman-filtered RSSI (the core contract calls it "Kalman RSSI"). It only feeds the trend.
     *
     * Does not mutate the caller's samples: the tracker keeps its own window.
     */
    fun update(nowSec: Double, distanceM: Double?, rssiDbm: Double? = null): WarmthState {
        val previous = lastLevel

        samples.removeAll {
            val age = nowSec - it.tSec
            age < 0.0 || age > medianWindowSec
        }
        val validDistance = distanceM?.takeIf { it.isFinite() && it >= 0.0 }
        if (validDistance != null) {
            samples.add(WarmthDistanceSample(nowSec, validDistance))
        }
        val median = medianDistanceM(samples, nowSec, medianWindowSec)

        rssiSamples.removeAll {
            val age = nowSec - it.tSec
            age < 0.0 || age > TREND_KEEP_SEC
        }
        val validRssi = rssiDbm?.takeIf { it.isFinite() }
        if (validRssi != null) {
            rssiSamples.add(WarmthRssiSample(nowSec, validRssi))
        }

        val startedAt = startedAtSec ?: nowSec.also { startedAtSec = it }
        val warmedUp = nowSec - startedAt > TREND_WARMUP_SEC
        val trend = if (warmedUp) trendFor(rssiSamples) else Trend.NONE

        val level = levelFor(median, previous)
        val changed = previous != null && level != null && level != previous
        lastLevel = level

        return WarmthState(
            level = level,
            distanceM = median,
            trend = trend,
            changed = changed,
            startedAt = startedAt,
        )
    }

    /**
     * New Find session: forgets the median window, the level, the session warm-up and the RSSI
     * history. Call this **before** the first [update] of a reopened Find (input `restart` in the
     * shared vectors); the next update starts `startedAt` at its `now`, restarts the 6 s warm-up
     * and reports `changed = false` because there is no previous level to change from.
     */
    fun reset() {
        samples.clear()
        rssiSamples.clear()
        lastLevel = null
        startedAtSec = null
    }

    companion object {
        /** Level names, hottest to coldest (same order and spelling as the core contract). */
        val LEVEL_NAMES: List<String> = listOf("very_hot", "hot", "warm", "cool", "cold")

        /** Upper bound (inclusive) of levels 0..3, in metres. */
        val BOUNDARIES_M: List<Double> = listOf(2.0, 10.0, 20.0, 50.0)

        /** Extra distance needed to go COLDER across boundary i (metres). */
        val HYSTERESIS_M: List<Double> = listOf(1.0, 1.0, 3.0, 3.0)

        const val MEDIAN_WINDOW_SEC = 2.0
        const val TREND_MIN_SPAN_SEC = 4.0
        const val TREND_MIN_DELTA_DB = 3.0

        /** No trend arrow until `now - startedAt > 6 s` (Kalman warm-up; 6 s is inclusive). */
        const val TREND_WARMUP_SEC = 6.0

        /** RSSI samples older than this are pruned. */
        const val TREND_KEEP_SEC = 10.0

        /** Haptic duration per level (ms); 0 means no vibration. Android presentation only. */
        const val HAPTIC_VERY_HOT_MS = 120L
        const val HAPTIC_HOT_MS = 80L
        const val HAPTIC_WARM_MS = 50L
        const val HAPTIC_COOL_MS = 25L
        const val HAPTIC_COLD_MS = 0L

        private val LEVELS = WarmthLevel.values()

        private fun nominalLevelIndex(distanceM: Double): Int {
            for (i in BOUNDARIES_M.indices) {
                if (distanceM <= BOUNDARIES_M[i]) return i
            }
            return BOUNDARIES_M.size
        }

        /**
         * Pure level mapping, matching `warmthLevel(distanceM, prevLevel)` in the core.
         *
         * A non-finite/null distance returns [previous] (or `null` when there is no history). A
         * negative distance is clamped to 0 (VERY_HOT). Going hotter happens at the nominal
         * boundary; going colder needs the boundary plus its hysteresis margin.
         */
        fun levelFor(distanceM: Double?, previous: WarmthLevel? = null): WarmthLevel? {
            if (distanceM == null || !distanceM.isFinite()) return previous

            val distance = max(0.0, distanceM)
            val nominal = nominalLevelIndex(distance)
            val previousIndex = previous?.ordinal
            if (previousIndex == null) return LEVELS[nominal]
            if (nominal <= previousIndex) return LEVELS[nominal]

            var level = previousIndex
            while (level < BOUNDARIES_M.size && distance > BOUNDARIES_M[level] + HYSTERESIS_M[level]) {
                level += 1
            }
            return LEVELS[level]
        }

        /**
         * Median of the finite, non-negative distances with age in `[0, windowSec]`; `null` when
         * none. Even count: mean of the two middle values (the core `medianDistanceM`).
         */
        fun medianDistanceM(
            samples: List<WarmthDistanceSample>,
            nowSec: Double,
            windowSec: Double = MEDIAN_WINDOW_SEC,
        ): Double? {
            val distances = samples
                .asSequence()
                .filter { it.tSec.isFinite() && it.distanceM.isFinite() && it.distanceM >= 0.0 }
                .filter {
                    val age = nowSec - it.tSec
                    age >= 0.0 && age <= windowSec
                }
                .map { it.distanceM }
                .sorted()
                .toList()
            if (distances.isEmpty()) return null
            val mid = distances.size / 2
            return if (distances.size % 2 == 1) {
                distances[mid]
            } else {
                (distances[mid - 1] + distances[mid]) / 2.0
            }
        }

        /**
         * Secondary trend, matching `warmthTrend`: compare the newest sample with the newest sample
         * at least [TREND_MIN_SPAN_SEC] older; `|delta| >= [TREND_MIN_DELTA_DB]` dB wins.
         */
        fun trendFor(rssiSamples: List<WarmthRssiSample>): Trend {
            if (rssiSamples.size < 2) return Trend.NONE
            val last = rssiSamples.last()
            if (!last.tSec.isFinite() || !last.rssiDbm.isFinite()) return Trend.NONE

            var reference: WarmthRssiSample? = null
            for (i in rssiSamples.size - 2 downTo 0) {
                val sample = rssiSamples[i]
                if (sample.tSec.isFinite() && sample.rssiDbm.isFinite() &&
                    last.tSec - sample.tSec >= TREND_MIN_SPAN_SEC
                ) {
                    reference = sample
                    break
                }
            }
            val past = reference ?: return Trend.NONE

            val delta = last.rssiDbm - past.rssiDbm
            return when {
                delta >= TREND_MIN_DELTA_DB -> Trend.CLOSER
                delta <= -TREND_MIN_DELTA_DB -> Trend.FARTHER
                else -> Trend.NONE
            }
        }

        /**
         * Best distance estimate for Find, matching `findDistanceM`: UWB, else GPS outside its
         * halo, else RSSI, else GPS inside its halo. Inputs may be null.
         */
        fun findDistanceM(
            uwbM: Double? = null,
            gpsDistanceM: Double? = null,
            gpsHaloM: Double? = null,
            rssiDistanceM: Double? = null,
        ): DistanceEstimate? {
            val uwb = uwbM?.takeIf { it.isFinite() && it >= 0.0 }
            if (uwb != null) return DistanceEstimate(uwb, DistanceSource.UWB)

            val gps = gpsDistanceM?.takeIf { it.isFinite() && it >= 0.0 }
            val halo = gpsHaloM?.takeIf { it.isFinite() && it >= 0.0 } ?: 0.0
            if (gps != null && gps > halo) return DistanceEstimate(gps, DistanceSource.GPS)

            val rssi = rssiDistanceM?.takeIf { it.isFinite() && it >= 0.0 }
            if (rssi != null) return DistanceEstimate(rssi, DistanceSource.RSSI)

            if (gps != null) return DistanceEstimate(gps, DistanceSource.GPS)
            return null
        }

        /** Haptic duration for a level, in milliseconds; 0 for [WarmthLevel.COLD] (no buzz). */
        fun hapticFor(level: WarmthLevel): Long = when (level) {
            WarmthLevel.VERY_HOT -> HAPTIC_VERY_HOT_MS
            WarmthLevel.HOT -> HAPTIC_HOT_MS
            WarmthLevel.WARM -> HAPTIC_WARM_MS
            WarmthLevel.COOL -> HAPTIC_COOL_MS
            WarmthLevel.COLD -> HAPTIC_COLD_MS
        }
    }
}

/** Main Find state: the level by distance. Ordered hottest to coldest (core level index order). */
enum class WarmthLevel {
    VERY_HOT,
    HOT,
    WARM,
    COOL,
    COLD,
}

/** Small secondary arrow; never the main state. */
enum class Trend {
    NONE,
    CLOSER,
    FARTHER,
}

/** Source of the best distance estimate used for the level. */
enum class DistanceSource {
    UWB,
    GPS,
    RSSI,
}

/** Best distance estimate + where it came from (see [FindWarmth.findDistanceM]). */
data class DistanceEstimate(
    val distanceM: Double,
    val source: DistanceSource,
)

/** One distance sample in the 2 s median window. */
data class WarmthDistanceSample(
    val tSec: Double,
    val distanceM: Double,
)

/** One (already Kalman-filtered) RSSI sample kept for the secondary trend. */
data class WarmthRssiSample(
    val tSec: Double,
    val rssiDbm: Double,
)

/**
 * Result of one [FindWarmth.update].
 *
 * @property level the headline level, from the 2 s median distance + hysteresis; `null` until a
 *   distance estimate exists (the UI shows "no estimate" rather than a false COLD).
 * @property distanceM the median distance used for [level] (`null` when this tick had no estimate).
 * @property trend secondary Kalman-RSSI trend; [Trend.NONE] unless the 3 dB / 4 s rule is met
 *   after the 6 s warm-up.
 * @property changed true only when [level] differs from the previous non-null level.
 * @property startedAt the `now` of the first step of the current Find session (or of the step
 *   after [FindWarmth.reset]); the 6 s trend warm-up is measured from here.
 */
data class WarmthState(
    val level: WarmthLevel?,
    val distanceM: Double?,
    val trend: Trend,
    val changed: Boolean,
    val startedAt: Double,
)
