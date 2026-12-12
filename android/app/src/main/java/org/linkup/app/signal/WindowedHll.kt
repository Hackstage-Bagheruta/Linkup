package org.linkup.app.signal

import java.text.NumberFormat
import java.util.Locale
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.round
import kotlin.math.roundToInt

/**
 * CAL-1 crowd-count calibration constants in ONE place (docs/research/crowd-calibration.md).
 *
 * ALL physical conversion constants below are marked **UNCALIBRATED** until validated by
 * the CAL-4 field calibration test (§9 of docs/research/crowd-calibration.md).
 */
object CrowdCalibration {
    /** Ring geometry: 8 buckets x 15 s = 120 s (2-minute sliding union), p = 11 (16 KB/scope). */
    const val BUCKET_COUNT: Int = 8
    const val BUCKET_DURATION_SEC: Long = 15L
    const val WINDOW_DURATION_SEC: Long = BUCKET_COUNT * BUCKET_DURATION_SEC // 120 s
    const val FAST_WINDOW_BUCKETS: Int = 2 // 30 s fast view
    const val HLL_PRECISION: Int = HllHash.DEFAULT_PRECISION // p = 11 -> m = 2048

    /** Foreground scan gating (CAL-1): hide estimate ("—") until >= 30 s scanning AND N >= 5. */
    const val MIN_FOREGROUND_SCAN_SEC: Double = 30.0
    const val MIN_DEVICE_COUNT: Int = 5

    /**
     * UNCALIBRATED: detectable advertising IDs per person (`a`).
     * Prior 0.6, plausible range [0.35, 1.0] (crowd-calibration.md §1, §4.4, §8).
     */
    const val UNCALIBRATED_IDS_PER_PERSON_MID: Double = 0.6
    const val UNCALIBRATED_IDS_PER_PERSON_LOW: Double = 0.35
    const val UNCALIBRATED_IDS_PER_PERSON_HIGH: Double = 1.0

    /**
     * UNCALIBRATED: probability of detecting an advertiser within the 2-minute foreground window (`p_det`).
     * Prior 0.9, plausible range [0.70, 0.95] (crowd-calibration.md §4.2, §4.4).
     */
    const val UNCALIBRATED_DETECTION_PROB_MID: Double = 0.9
    const val UNCALIBRATED_DETECTION_PROB_LOW: Double = 0.70
    const val UNCALIBRATED_DETECTION_PROB_HIGH: Double = 0.95

    /**
     * UNCALIBRATED: baseline static BLE beacons subtracted before dividing by (a * p_det).
     * Measured on empty venue during CAL-4; defaults to 0.
     */
    const val UNCALIBRATED_STATIC_DEVICES: Double = 0.0

    const val UNAVAILABLE_LABEL: String = "\u2014"
}

/**
 * Converted attendee people range from a windowed BLE device estimate (`CAL-1`).
 */
data class PeopleEstimate(
    val deviceCount: Int,
    val activeForegroundSec: Double,
    val available: Boolean,
    val peopleLow: Int?,
    val peopleMid: Int?,
    val peopleHigh: Int?,
    val displayText: String,
)

object CrowdPeopleEstimator {

    /**
     * Converts windowed unique BLE devices [deviceCount] into an attendee range using:
     * `people = (N - N_static) / (a * p_det)` with `a in [0.35, 1.0]` (prior 0.6), `p_det = 0.9`.
     *
     * Returns [PeopleEstimate.available] == false and `displayText == "—"` whenever
     * `activeForegroundSec < 30` or `deviceCount < 5`.
     */
    fun estimate(
        deviceCount: Int,
        activeForegroundSec: Double,
        staticDevices: Double = CrowdCalibration.UNCALIBRATED_STATIC_DEVICES,
        idsPerPersonMid: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_MID,
        idsPerPersonLow: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_LOW,
        idsPerPersonHigh: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_HIGH,
        detectionProbMid: Double = CrowdCalibration.UNCALIBRATED_DETECTION_PROB_MID,
    ): PeopleEstimate {
        val safeN = max(0, deviceCount)
        val safeFg = if (activeForegroundSec.isFinite()) max(0.0, activeForegroundSec) else 0.0
        if (safeFg < CrowdCalibration.MIN_FOREGROUND_SCAN_SEC || safeN < CrowdCalibration.MIN_DEVICE_COUNT) {
            return PeopleEstimate(
                deviceCount = safeN,
                activeForegroundSec = safeFg,
                available = false,
                peopleLow = null,
                peopleMid = null,
                peopleHigh = null,
                displayText = CrowdCalibration.UNAVAILABLE_LABEL,
            )
        }

        val effectiveN = max(1.0, safeN.toDouble() - max(0.0, staticDevices))
        val rawLow = effectiveN / (idsPerPersonHigh * detectionProbMid)
        val rawMid = effectiveN / (idsPerPersonMid * detectionProbMid)
        val rawHigh = effectiveN / (idsPerPersonLow * detectionProbMid)

        val low = roundRangeEdge(rawLow).coerceAtLeast(1)
        val mid = roundRangeEdge(rawMid).coerceAtLeast(low)
        val high = roundRangeEdge(rawHigh).coerceAtLeast(low)

        val text = formatPeopleAround(low, high)
        return PeopleEstimate(
            deviceCount = safeN,
            activeForegroundSec = safeFg,
            available = true,
            peopleLow = low,
            peopleMid = mid,
            peopleHigh = high,
            displayText = text,
        )
    }

    /**
     * Rounds a range edge to 1–2 significant figures for honest uncertainty communication:
     * e.g. 778 -> 800, 2222 -> 2,200 (or 2,000 for 1 sig fig at >= 1000 when clean).
     * Specifically:
     * - < 20: nearest 1
     * - 20..99: nearest 5
     * - 100..999: nearest 50 (1–2 sig figs; e.g. 778 -> 800)
     * - 1,000..9,999: nearest 200 if < 2,000 else nearest 500 (e.g. 2222 -> 2,000)
     * - >= 10,000: 2 significant figures
     */
    fun roundRangeEdge(value: Double): Int {
        if (!value.isFinite() || value <= 0.0) return 0
        val v = value
        return when {
            v < 20.0 -> round(v).toInt().coerceAtLeast(1)
            v < 100.0 -> (round(v / 5.0) * 5.0).toInt()
            v < 1_000.0 -> (round(v / 100.0) * 100.0).toInt().coerceAtLeast(100)
            v < 10_000.0 -> (round(v / 500.0) * 500.0).toInt()
            else -> {
                val mag = 10.0.pow(floor(log10(v)) - 1.0)
                (round(v / mag) * mag).toInt()
            }
        }
    }

    fun formatPeopleAround(low: Int, high: Int): String {
        val fmt = NumberFormat.getIntegerInstance(Locale.US)
        return if (low >= high) {
            "About ${fmt.format(low)} people around"
        } else {
            "About ${fmt.format(low)}\u2013${fmt.format(high)} people around"
        }
    }
}

/**
 * Time-windowed HyperLogLog ring (CAL-1): 8 sub-sketches x 15 s (2-minute sliding union),
 * precision p = 11 (2048 registers per bucket -> 16 KB per scope), wall-clock rotation
 * `bucketId = floor(nowSec / 15)`.
 *
 * Replaces cumulative-forever HLL so rotating BLE RPAs (~15 min) cannot inflate counts
 * over hours of festival dwell.
 */
class WindowedHll(
    val precision: Int = CrowdCalibration.HLL_PRECISION,
    val bucketCount: Int = CrowdCalibration.BUCKET_COUNT,
    val bucketDurationSec: Long = CrowdCalibration.BUCKET_DURATION_SEC,
) {
    private class BucketSlot(
        var bucketId: Long = Long.MIN_VALUE,
        val sketch: HyperLogLog,
    )

    init {
        require(bucketCount >= 1) { "bucketCount must be >= 1, got $bucketCount" }
        require(bucketDurationSec >= 1L) { "bucketDurationSec must be >= 1, got $bucketDurationSec" }
    }

    private val slots: Array<BucketSlot> = Array(bucketCount) {
        BucketSlot(Long.MIN_VALUE, HyperLogLog(precision))
    }
    private var latestBucketId: Long = Long.MIN_VALUE

    fun windowDurationSec(): Long = bucketCount * bucketDurationSec

    fun memoryBytes(): Int = bucketCount * (1 shl precision)

    fun bucketIdFor(timestampSec: Long): Long = Math.floorDiv(timestampSec, bucketDurationSec)

    @Synchronized
    fun add(deviceAddr: String, nowSec: Long) {
        val slot = slotForWrite(nowSec) ?: return
        slot.sketch.add(deviceAddr)
    }

    @Synchronized
    fun add(deviceAddr: ByteArray, nowSec: Long) {
        val slot = slotForWrite(nowSec) ?: return
        slot.sketch.add(deviceAddr)
    }

    /**
     * Merges a peer sketch strictly into its matching wall-clock [bucketId] so cross-phone
     * merges never re-introduce cumulative time drift (crowd-calibration.md §5).
     */
    @Synchronized
    fun mergeBucket(bucketId: Long, other: HyperLogLog, nowSec: Long): Boolean {
        val cur = bucketIdFor(nowSec)
        val minValid = cur - (bucketCount - 1)
        if (bucketId < minValid || bucketId > cur) return false
        if (bucketId > latestBucketId) latestBucketId = bucketId
        val idx = Math.floorMod(bucketId, bucketCount.toLong()).toInt()
        val slot = slots[idx]
        if (slot.bucketId != bucketId) {
            slot.sketch.reset()
            slot.bucketId = bucketId
        }
        slot.sketch.merge(other)
        return true
    }

    @Synchronized
    fun unionSketch(nowSec: Long, lastBuckets: Int = bucketCount): HyperLogLog {
        val count = lastBuckets.coerceIn(1, bucketCount)
        val cur = bucketIdFor(nowSec)
        val minValid = cur - (count - 1)
        val union = HyperLogLog(precision)
        for (slot in slots) {
            if (slot.bucketId in minValid..cur) {
                union.merge(slot.sketch)
            }
        }
        return union
    }

    @Synchronized
    fun estimate(nowSec: Long): Double = unionSketch(nowSec, bucketCount).estimate()

    /** Fast 30-second view (union of the latest 2 buckets). */
    @Synchronized
    fun fastEstimate(nowSec: Long): Double =
        unionSketch(nowSec, min(CrowdCalibration.FAST_WINDOW_BUCKETS, bucketCount)).estimate()

    @Synchronized
    fun activeBucketCount(nowSec: Long): Int {
        val cur = bucketIdFor(nowSec)
        val minValid = cur - (bucketCount - 1)
        return slots.count { it.bucketId in minValid..cur }
    }

    @Synchronized
    fun reset() {
        for (slot in slots) {
            slot.bucketId = Long.MIN_VALUE
            slot.sketch.reset()
        }
        latestBucketId = Long.MIN_VALUE
    }

    private fun slotForWrite(nowSec: Long): BucketSlot? {
        val bId = bucketIdFor(nowSec)
        if (latestBucketId != Long.MIN_VALUE && bId <= latestBucketId - bucketCount) {
            // Sample already expired outside the active window
            return null
        }
        if (latestBucketId == Long.MIN_VALUE || bId > latestBucketId) {
            latestBucketId = bId
        }
        val idx = Math.floorMod(bId, bucketCount.toLong()).toInt()
        val slot = slots[idx]
        if (slot.bucketId != bId) {
            slot.sketch.reset()
            slot.bucketId = bId
        }
        return slot
    }
}

/**
 * Tracks active foreground/screen-on BLE scanning time within the rolling 2-minute window
 * so backgrounded or freshly started sessions (< 30 s active scanning) show "—" instead of
 * undercounting (CAL-1, crowd-calibration.md §4.2).
 */
class ForegroundScanTracker(
    private val windowSec: Double = CrowdCalibration.WINDOW_DURATION_SEC.toDouble(),
) {
    private data class Interval(val startSec: Double, val endSec: Double)

    private val closedIntervals = ArrayDeque<Interval>()
    private var openStartSec: Double? = null

    @Synchronized
    fun isForegroundScanning(): Boolean = openStartSec != null

    @Synchronized
    fun setForegroundScanning(active: Boolean, nowSec: Double) {
        if (!nowSec.isFinite()) return
        if (active) {
            if (openStartSec == null) {
                openStartSec = nowSec
            }
        } else {
            val start = openStartSec
            if (start != null) {
                if (nowSec > start) {
                    closedIntervals.addLast(Interval(start, nowSec))
                }
                openStartSec = null
            }
        }
        prune(nowSec)
    }

    @Synchronized
    fun activeSecondsInWindow(nowSec: Double): Double {
        if (!nowSec.isFinite()) return 0.0
        prune(nowSec)
        val windowStart = nowSec - windowSec
        var total = 0.0
        for (iv in closedIntervals) {
            val s = max(iv.startSec, windowStart)
            val e = min(iv.endSec, nowSec)
            if (e > s) total += (e - s)
        }
        val open = openStartSec
        if (open != null) {
            val s = max(open, windowStart)
            if (nowSec > s) total += (nowSec - s)
        }
        return total.coerceIn(0.0, windowSec)
    }

    @Synchronized
    fun reset(nowSec: Double? = null) {
        closedIntervals.clear()
        if (openStartSec != null) {
            openStartSec = nowSec
        }
    }

    private fun prune(nowSec: Double) {
        val cutoff = nowSec - windowSec
        while (closedIntervals.isNotEmpty() && closedIntervals.first().endSec <= cutoff) {
            closedIntervals.removeFirst()
        }
    }
}

/**
 * Per-stage windowed crowd aggregator backed by [WindowedHll] + [ForegroundScanTracker].
 * Preserves existing [StageCrowdEstimate] / [TotalCrowdEstimate] fields while adding
 * time-windowed expiration and converted [PeopleEstimate] ranges (CAL-1).
 */
class WindowedStageCrowdAggregator(
    val precision: Int = CrowdCalibration.HLL_PRECISION,
    val thresholds: CrowdThresholds = HllHash.DEFAULT_THRESHOLDS,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val clockDoubleSec: () -> Double = { System.currentTimeMillis() / 1000.0 },
) {
    private val stages = LinkedHashMap<String, WindowedHll>()
    private val fgTracker = ForegroundScanTracker()

    @Synchronized
    fun setForegroundScanning(active: Boolean, nowSec: Double = clockDoubleSec()) {
        fgTracker.setForegroundScanning(active, nowSec)
    }

    @Synchronized
    fun isForegroundScanning(): Boolean = fgTracker.isForegroundScanning()

    @Synchronized
    fun activeForegroundSeconds(nowSec: Double = clockDoubleSec()): Double =
        fgTracker.activeSecondsInWindow(nowSec)

    @Synchronized
    fun getOrCreateStage(stageId: String): WindowedHll {
        require(stageId.isNotBlank()) { "stageId must be a non-empty string" }
        return stages.getOrPut(stageId) { WindowedHll(precision) }
    }

    @Synchronized
    fun observe(stageId: String, deviceAddr: String, nowSec: Long = clockSec()) {
        getOrCreateStage(stageId).add(deviceAddr, nowSec)
    }

    @Synchronized
    fun observe(stageId: String, deviceAddr: ByteArray, nowSec: Long = clockSec()) {
        getOrCreateStage(stageId).add(deviceAddr, nowSec)
    }

    @Synchronized
    fun resetAll(nowSec: Double = clockDoubleSec()) {
        stages.clear()
        fgTracker.reset(nowSec)
    }

    @Synchronized
    fun estimateStage(
        stageId: String,
        nowSec: Long = clockSec(),
        nowDoubleSec: Double = nowSec.toDouble(),
    ): Pair<StageCrowdEstimate, PeopleEstimate> {
        val fgSec = fgTracker.activeSecondsInWindow(nowDoubleSec)
        val ring = stages[stageId]
        val estimated = ring?.estimate(nowSec)?.roundToInt() ?: 0
        val stageEst = StageCrowdEstimate(
            stageId = stageId,
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            memoryBytes = ring?.memoryBytes() ?: 0,
        )
        val people = CrowdPeopleEstimator.estimate(estimated, fgSec)
        return stageEst to people
    }

    @Synchronized
    fun estimateTotalUnique(
        nowSec: Long = clockSec(),
        nowDoubleSec: Double = nowSec.toDouble(),
    ): Pair<TotalCrowdEstimate, PeopleEstimate> {
        val fgSec = fgTracker.activeSecondsInWindow(nowDoubleSec)
        val union = HyperLogLog(precision)
        var totalMem = 0
        for (ring in stages.values) {
            union.merge(ring.unionSketch(nowSec))
            totalMem += ring.memoryBytes()
        }
        val estimated = union.estimate().roundToInt()
        val totalEst = TotalCrowdEstimate(
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            stageCount = stages.size,
            totalMemoryBytes = totalMem,
        )
        val people = CrowdPeopleEstimator.estimate(estimated, fgSec)
        return totalEst to people
    }
}
