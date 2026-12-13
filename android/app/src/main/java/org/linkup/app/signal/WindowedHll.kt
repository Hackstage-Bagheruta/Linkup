package org.linkup.app.signal

import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/**
 * CAL-1 crowd-count calibration constants in ONE place (docs/research/crowd-calibration.md).
 * Exact parity with `core/signal/windowed_hll.mjs` (`CAL1_CONSTANTS`) & `ios/LinkUp/Signal/WindowedCrowd.swift`.
 *
 * Physical people-model constants (`A_*`, `P_DET`, `N_STATIC`) are marked **UNCALIBRATED** until
 * fitted in the CAL-4 field calibration test (docs/research/crowd-calibration.md §9 / §10).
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
     */
    const val UNCALIBRATED_DETECTION_PROB_MID: Double = 0.9

    /**
     * UNCALIBRATED: baseline static BLE beacons subtracted before dividing by (a * p_det).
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

    /** Half-up integer rounding matching JS `Math.round(value)` for non-negative values. */
    fun roundHalfUp(value: Double): Int {
        if (!value.isFinite() || value <= 0.0) return 0
        return floor(value + 0.5).toInt()
    }

    /**
     * Rounds a positive count to 1 significant figure, or 2 when the leading digit is 1
     * (778 -> 800, 2222 -> 2000, 1460 -> 1500, 5.56 -> 6). Half rounds up.
     * Exact parity with `core/signal/windowed_hll.mjs#roundPeople`.
     */
    fun roundPeople(value: Double): Int {
        val v = roundHalfUp(value)
        if (v <= 0) return 0
        val s = v.toString()
        val digits = s.length
        val sig = if (s[0] == '1') 2 else 1
        if (digits <= sig) return v
        val factor = 10.0.pow(digits - sig)
        return roundHalfUp(v.toDouble() / factor) * factor.toInt()
    }

    /** Locale-independent integer formatting with "," thousands separators. */
    fun formatThousands(n: Int): String {
        val s = n.toString()
        if (s.length <= 3) return s
        val sb = StringBuilder(s.length + s.length / 3)
        var rem = s.length % 3
        if (rem == 0) rem = 3
        sb.append(s, 0, rem)
        var i = rem
        while (i < s.length) {
            sb.append(',').append(s, i, i + 3)
            i += 3
        }
        return sb.toString()
    }

    /**
     * Converts raw windowed HLL device estimate [rawEstimate] + [activeForegroundSec] into
     * an attendee people range matching `core/signal/windowed_hll.mjs#crowdDisplay` verbatim.
     */
    fun estimateFromRaw(
        rawEstimate: Double,
        activeForegroundSec: Double,
        staticDevices: Double = CrowdCalibration.UNCALIBRATED_STATIC_DEVICES,
        idsPerPersonMid: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_MID,
        idsPerPersonLow: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_LOW,
        idsPerPersonHigh: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_HIGH,
        detectionProbMid: Double = CrowdCalibration.UNCALIBRATED_DETECTION_PROB_MID,
    ): PeopleEstimate {
        val devices = roundHalfUp(rawEstimate)
        val safeFg = if (activeForegroundSec.isFinite()) max(0.0, activeForegroundSec) else 0.0
        val base = devices.toDouble() - max(0.0, staticDevices)
        if (safeFg < CrowdCalibration.MIN_FOREGROUND_SCAN_SEC ||
            devices < CrowdCalibration.MIN_DEVICE_COUNT ||
            base <= 0.0
        ) {
            return PeopleEstimate(
                deviceCount = devices,
                activeForegroundSec = safeFg,
                available = false,
                peopleLow = null,
                peopleMid = null,
                peopleHigh = null,
                displayText = CrowdCalibration.UNAVAILABLE_LABEL,
            )
        }

        val low = roundPeople(base / (idsPerPersonHigh * detectionProbMid))
        val mid = roundPeople(base / (idsPerPersonMid * detectionProbMid))
        val high = roundPeople(base / (idsPerPersonLow * detectionProbMid))

        val text = formatPeopleAround(low, high)
        return PeopleEstimate(
            deviceCount = devices,
            activeForegroundSec = safeFg,
            available = true,
            peopleLow = low,
            peopleMid = mid,
            peopleHigh = high,
            displayText = text,
        )
    }

    fun estimate(
        deviceCount: Int,
        activeForegroundSec: Double,
        staticDevices: Double = CrowdCalibration.UNCALIBRATED_STATIC_DEVICES,
        idsPerPersonMid: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_MID,
        idsPerPersonLow: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_LOW,
        idsPerPersonHigh: Double = CrowdCalibration.UNCALIBRATED_IDS_PER_PERSON_HIGH,
        detectionProbMid: Double = CrowdCalibration.UNCALIBRATED_DETECTION_PROB_MID,
    ): PeopleEstimate = estimateFromRaw(
        rawEstimate = max(0, deviceCount).toDouble(),
        activeForegroundSec = activeForegroundSec,
        staticDevices = staticDevices,
        idsPerPersonMid = idsPerPersonMid,
        idsPerPersonLow = idsPerPersonLow,
        idsPerPersonHigh = idsPerPersonHigh,
        detectionProbMid = detectionProbMid,
    )

    fun formatPeopleAround(low: Int, high: Int): String =
        if (low == high) {
            "About ${formatThousands(low)} people around"
        } else {
            "About ${formatThousands(low)}\u2013${formatThousands(high)} people around"
        }
}

/**
 * Time-windowed HyperLogLog ring (CAL-1): 8 sub-sketches x 15 s (2-minute sliding union),
 * precision p = 11 (2048 registers per bucket -> 16 KB per scope), wall-clock rotation
 * `epoch = floor(t / 15)`, plus per-bucket foreground scan second accounting.
 *
 * Bit-exact Kotlin port of `core/signal/windowed_hll.mjs#WindowedHll` (verified against
 * `core/signal/traces/windowed_hll_vectors.json`).
 */
class WindowedHll(
    val precision: Int = CrowdCalibration.HLL_PRECISION,
    val bucketCount: Int = CrowdCalibration.BUCKET_COUNT,
    val bucketDurationSec: Long = CrowdCalibration.BUCKET_DURATION_SEC,
) {
    private class BucketSlot(
        var epoch: Long = Long.MIN_VALUE,
        val sketch: HyperLogLog,
        var scanSec: Double = 0.0,
    )

    init {
        require(bucketCount >= 1) { "bucketCount must be >= 1, got $bucketCount" }
        require(bucketDurationSec >= 1L) { "bucketDurationSec must be >= 1, got $bucketDurationSec" }
    }

    private val slots: Array<BucketSlot> = Array(bucketCount) {
        BucketSlot(Long.MIN_VALUE, HyperLogLog(precision), 0.0)
    }

    fun windowDurationSec(): Long = bucketCount * bucketDurationSec

    fun memoryBytes(): Int = bucketCount * (1 shl precision)

    fun epochOf(tSec: Double): Long = floor(tSec / bucketDurationSec.toDouble()).toLong()

    fun bucketIdFor(timestampSec: Long): Long = Math.floorDiv(timestampSec, bucketDurationSec)

    private fun slotFor(epoch: Long): BucketSlot? {
        val index = Math.floorMod(epoch, bucketCount.toLong()).toInt()
        val slot = slots[index]
        if (slot.epoch == epoch) return slot
        if (slot.epoch > epoch) return null // late observation for a bucket already recycled
        slot.epoch = epoch
        slot.sketch.reset()
        slot.scanSec = 0.0
        return slot
    }

    @Synchronized
    fun add(deviceAddr: String, nowSec: Double) {
        slotFor(epochOf(nowSec))?.sketch?.add(deviceAddr)
    }

    @Synchronized
    fun add(deviceAddr: String, nowSec: Long) {
        slotFor(bucketIdFor(nowSec))?.sketch?.add(deviceAddr)
    }

    @Synchronized
    fun add(deviceAddr: ByteArray, nowSec: Long) {
        slotFor(bucketIdFor(nowSec))?.sketch?.add(deviceAddr)
    }

    /**
     * Credits [startSec, endSec) of active, unfiltered foreground scanning, split across 15 s buckets.
     * Exact parity with `core/signal/windowed_hll.mjs#recordScanInterval`.
     */
    @Synchronized
    fun recordScanInterval(startSec: Double, endSec: Double) {
        if (!(endSec > startSec)) return
        var t = startSec
        while (t < endSec) {
            val epoch = epochOf(t)
            val bucketEnd = (epoch + 1L).toDouble() * bucketDurationSec.toDouble()
            val until = min(endSec, bucketEnd)
            val slot = slotFor(epoch)
            if (slot != null) {
                slot.scanSec += (until - t)
            }
            t = until
        }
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
        val slot = slotFor(bucketId) ?: return false
        slot.sketch.merge(other)
        return true
    }

    @Synchronized
    fun unionSketch(nowSec: Double, lastBuckets: Int = bucketCount): HyperLogLog {
        val count = lastBuckets.coerceIn(1, bucketCount)
        val cur = epochOf(nowSec)
        val minExclusive = cur - count
        val union = HyperLogLog(precision)
        for (slot in slots) {
            if (slot.epoch != Long.MIN_VALUE && slot.epoch <= cur && slot.epoch > minExclusive) {
                union.merge(slot.sketch)
            }
        }
        return union
    }

    @Synchronized
    fun unionSketch(nowSec: Long, lastBuckets: Int = bucketCount): HyperLogLog =
        unionSketch(nowSec.toDouble(), lastBuckets)

    @Synchronized
    fun estimate(nowSec: Double): Double = unionSketch(nowSec, bucketCount).estimate()

    @Synchronized
    fun estimate(nowSec: Long): Double = estimate(nowSec.toDouble())

    @Synchronized
    fun foregroundSec(nowSec: Double): Double {
        val cur = epochOf(nowSec)
        val minExclusive = cur - bucketCount
        var total = 0.0
        for (slot in slots) {
            if (slot.epoch != Long.MIN_VALUE && slot.epoch <= cur && slot.epoch > minExclusive) {
                total += slot.scanSec
            }
        }
        return total
    }

    @Synchronized
    fun display(nowSec: Double): PeopleEstimate =
        CrowdPeopleEstimator.estimateFromRaw(estimate(nowSec), foregroundSec(nowSec))

    /** Fast 30-second view (union of the latest 2 buckets). */
    @Synchronized
    fun fastEstimate(nowSec: Long): Double =
        unionSketch(nowSec, min(CrowdCalibration.FAST_WINDOW_BUCKETS, bucketCount)).estimate()

    @Synchronized
    fun activeBucketCount(nowSec: Long): Int {
        val cur = bucketIdFor(nowSec)
        val minExclusive = cur - bucketCount
        return slots.count { it.epoch != Long.MIN_VALUE && it.epoch <= cur && it.epoch > minExclusive }
    }

    @Synchronized
    fun reset() {
        for (slot in slots) {
            slot.epoch = Long.MIN_VALUE
            slot.sketch.reset()
            slot.scanSec = 0.0
        }
    }
}

/**
 * Tracks active foreground/screen-on BLE scanning intervals and credits them into bucketed
 * [WindowedHll] scan accounting on every transition or query (CAL-1).
 */
class ForegroundScanTracker(
    private val windowSec: Double = CrowdCalibration.WINDOW_DURATION_SEC.toDouble(),
) {
    private val accountingRing = WindowedHll(
        precision = 4, // tiny 16-byte helper solely for per-bucket scanSec parity
        bucketCount = CrowdCalibration.BUCKET_COUNT,
        bucketDurationSec = CrowdCalibration.BUCKET_DURATION_SEC,
    )
    private var openStartSec: Double? = null

    @Synchronized
    fun isForegroundScanning(): Boolean = openStartSec != null

    @Synchronized
    fun setForegroundScanning(active: Boolean, nowSec: Double) {
        if (!nowSec.isFinite()) return
        val start = openStartSec
        if (active) {
            if (start == null) {
                openStartSec = nowSec
            } else if (nowSec > start) {
                accountingRing.recordScanInterval(start, nowSec)
                openStartSec = nowSec
            }
        } else {
            if (start != null) {
                if (nowSec > start) {
                    accountingRing.recordScanInterval(start, nowSec)
                }
                openStartSec = null
            }
        }
    }

    @Synchronized
    fun activeSecondsInWindow(nowSec: Double): Double {
        if (!nowSec.isFinite()) return 0.0
        val start = openStartSec
        if (start != null && nowSec > start) {
            accountingRing.recordScanInterval(start, nowSec)
            openStartSec = nowSec
        }
        return accountingRing.foregroundSec(nowSec).coerceIn(0.0, windowSec)
    }

    @Synchronized
    fun reset(nowSec: Double? = null) {
        accountingRing.reset()
        if (openStartSec != null) {
            openStartSec = nowSec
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

    /**
     * CAL-4 (task 67fd8ba6): the raw 2-minute HLL union for one scope, unrounded, so `cal-v1.jsonl`
     * records the same `n_window` a fitter would compute from the estimator instead of a rounded UI
     * count. Returns 0.0 for a scope that has not been observed yet.
     */
    @Synchronized
    fun rawEstimate(stageId: String, nowSec: Double = clockDoubleSec()): Double =
        stages[stageId]?.estimate(nowSec) ?: 0.0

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
        val raw = ring?.estimate(nowDoubleSec) ?: 0.0
        val estimated = CrowdPeopleEstimator.roundHalfUp(raw)
        val stageEst = StageCrowdEstimate(
            stageId = stageId,
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            memoryBytes = ring?.memoryBytes() ?: 0,
        )
        val people = CrowdPeopleEstimator.estimateFromRaw(raw, fgSec)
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
            union.merge(ring.unionSketch(nowDoubleSec))
            totalMem += ring.memoryBytes()
        }
        val raw = union.estimate()
        val estimated = CrowdPeopleEstimator.roundHalfUp(raw)
        val totalEst = TotalCrowdEstimate(
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            stageCount = stages.size,
            totalMemoryBytes = totalMem,
        )
        val people = CrowdPeopleEstimator.estimateFromRaw(raw, fgSec)
        return totalEst to people
    }
}
