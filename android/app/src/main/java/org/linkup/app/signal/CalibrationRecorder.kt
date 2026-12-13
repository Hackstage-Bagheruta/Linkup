package org.linkup.app.signal

import java.io.File
import java.io.FileOutputStream
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max

/**
 * CAL-4 calibration logging (DEBUG builds only; docs/CALIBRATION_PLAN.md §2).
 *
 * Bit-for-bit port of `ios/LinkUp/Signal/CalibrationRecorder.swift`: one JSON object per finished
 * 15 s bucket, appended to `cal-v1.jsonl`, and the record field names are the contract with
 * `tools/calibrate.py` (which fits the Android and the iOS radio constants from the same logs —
 * that is the whole point of this port). Only `os` differs: `"android"`.
 *
 * Privacy: non-LinkUp advertisers are never written, not even hashed; they only raise the counts.
 * LinkUp peers appear by `user_id` (16 hex, same form as LOG-v1 `peer`).
 */

/**
 * One LinkUp peer heard inside a bucket: nearest-rank 75th percentile of its raw RSSI samples and the
 * sample count actually considered (≤ [CalibrationRecorder.MAX_SAMPLES_PER_DEVICE]).
 */
data class CalibrationPeerRecord(
    val id: String,
    val rssiP75: Int,
    val n: Int,
)

/**
 * One finished 15 s bucket, as written to `cal-v1.jsonl`.
 *
 * JSON keys (alphabetical, matching the iOS `JSONEncoder.sortedKeys` output and the golden file in
 * `android/app/src/test/resources/cal4/`):
 * `bucket_devices, bucket_start_ms, close_ring_dbm, close_ring_n, dev, dropped_devices, fg_sec, kind,
 *  model, n_window, os, peers[{id,n,rssi_p75}], ts_ms, v`.
 */
data class CalibrationWindowRecord(
    val dev: String,
    val model: String,
    val bucketStartMs: Long,
    val tsMs: Long,
    val nWindow: Double,
    val closeRingN: Int,
    val closeRingDbm: Int,
    val fgSec: Double,
    val bucketDevices: Int,
    val droppedDevices: Int,
    val peers: List<CalibrationPeerRecord>,
    val os: String = CalibrationRecorder.OS,
    val v: Int = CalibrationRecorder.VERSION,
    val kind: String = CalibrationRecorder.KIND,
) {
    /** One UTF-8 JSONL line (no trailing newline; the store adds it). */
    fun toJsonLine(): String {
        val sb = StringBuilder(256)
        sb.append('{')
        sb.append("\"bucket_devices\":").append(bucketDevices).append(',')
        sb.append("\"bucket_start_ms\":").append(bucketStartMs).append(',')
        sb.append("\"close_ring_dbm\":").append(closeRingDbm).append(',')
        sb.append("\"close_ring_n\":").append(closeRingN).append(',')
        sb.append("\"dev\":").append(jsonString(dev)).append(',')
        sb.append("\"dropped_devices\":").append(droppedDevices).append(',')
        sb.append("\"fg_sec\":").append(jsonNumber(fgSec, 1)).append(',')
        sb.append("\"kind\":").append(jsonString(kind)).append(',')
        sb.append("\"model\":").append(jsonString(model)).append(',')
        sb.append("\"n_window\":").append(jsonNumber(nWindow, 2)).append(',')
        sb.append("\"os\":").append(jsonString(os)).append(',')
        sb.append("\"peers\":[")
        peers.forEachIndexed { index, peer ->
            if (index > 0) sb.append(',')
            sb.append('{')
            sb.append("\"id\":").append(jsonString(peer.id)).append(',')
            sb.append("\"n\":").append(peer.n).append(',')
            sb.append("\"rssi_p75\":").append(peer.rssiP75)
            sb.append('}')
        }
        sb.append("],")
        sb.append("\"ts_ms\":").append(tsMs).append(',')
        sb.append("\"v\":").append(v)
        sb.append('}')
        return sb.toString()
    }

    companion object {
        /** Minimal JSON string encoder: the record carries hex ids and a hardware model only. */
        internal fun jsonString(value: String): String {
            val sb = StringBuilder(value.length + 2)
            sb.append('"')
            for (ch in value) {
                when (ch) {
                    '"' -> sb.append("\\\"")
                    '\\' -> sb.append("\\\\")
                    '\n' -> sb.append("\\n")
                    '\r' -> sb.append("\\r")
                    '\t' -> sb.append("\\t")
                    '\b' -> sb.append("\\b")
                    '\u000C' -> sb.append("\\f")
                    else -> if (ch < ' ') {
                        sb.append(String.format(Locale.US, "\\u%04x", ch.code))
                    } else {
                        sb.append(ch)
                    }
                }
            }
            sb.append('"')
            return sb.toString()
        }

        /** Fixed-point number with at least one decimal, never `1.0E-4` (Python `json` parity). */
        internal fun jsonNumber(value: Double, decimals: Int): String {
            if (!value.isFinite()) return "0.0"
            var text = String.format(Locale.US, "%.${decimals}f", value)
            if (text.contains('.')) {
                text = text.trimEnd('0')
                if (text.endsWith('.')) text += "0"
            }
            return text
        }
    }
}

/**
 * Collects per-bucket RSSI samples for the CAL-4 logs. Pure value type driven by the caller's clock,
 * so it is unit-testable off-device. The caller must call [rollIfNeeded] *before* letting the crowd
 * estimator recycle the oldest 15 s slot, so `n_window` still covers the bucket that just closed.
 */
class CalibrationRecorder(
    val bucketSec: Double = CrowdCalibration.BUCKET_DURATION_SEC.toDouble(),
    bucketCount: Int = CrowdCalibration.BUCKET_COUNT,
    val closeRingDbm: Int = CLOSE_RING_DBM,
) {
    /** A bucket that just ended; the caller adds `n_window` / `fg_sec` from its estimator. */
    data class FinishedBucket(
        val epoch: Long,
        val startSec: Double,
        val endSec: Double,
        val closeRingN: Int,
        val bucketDevices: Int,
        val droppedDevices: Int,
        val peers: List<CalibrationPeerRecord>,
    )

    val bucketCount: Int = max(1, bucketCount)

    private var currentEpoch: Long? = null
    private val ambient = HashMap<String, MutableList<Int>>()
    private val peers = HashMap<String, MutableList<Int>>()
    private var droppedDevices = 0

    /** Close-ring address sets of recent buckets, oldest first (at most [bucketCount]). */
    private val closeSets = ArrayList<Pair<Long, Set<String>>>(bucketCount)

    fun epochOf(tSec: Double): Long = floor(tSec / bucketSec).toLong()

    /**
     * Finishes the open bucket if [nowSec] lies in a later bucket. Returns `null` otherwise.
     * Must be called for each elapsed bucket, oldest first, so no bucket is skipped.
     */
    @Synchronized
    fun rollIfNeeded(nowSec: Double): FinishedBucket? {
        val epoch = epochOf(nowSec)
        val open = currentEpoch
        if (open == null) {
            currentEpoch = epoch
            return null
        }
        if (epoch <= open) return null

        val closeIds = HashSet<String>()
        for ((id, samples) in ambient) {
            val p = p75(samples)
            if (p != null && p >= closeRingDbm) closeIds.add(id)
        }
        closeSets.add(open to closeIds)
        closeSets.removeAll { it.first <= open - bucketCount }
        val union = HashSet<String>()
        for (entry in closeSets) union.addAll(entry.second)

        val peerRecords = peers.keys.sorted().mapNotNull { id ->
            val samples = peers[id] ?: return@mapNotNull null
            val p = p75(samples) ?: return@mapNotNull null
            CalibrationPeerRecord(id = id, rssiP75 = p, n = samples.size)
        }

        val finished = FinishedBucket(
            epoch = open,
            startSec = open.toDouble() * bucketSec,
            endSec = (open + 1L).toDouble() * bucketSec,
            closeRingN = union.size,
            bucketDevices = ambient.size,
            droppedDevices = droppedDevices,
            peers = peerRecords,
        )
        currentEpoch = epoch
        ambient.clear()
        peers.clear()
        droppedDevices = 0
        return finished
    }

    /** Any advertiser (rotating address / BLE address), as fed to the crowd estimator. */
    @Synchronized
    fun observeAmbient(address: String, rssi: Int, atSec: Double) {
        if (!isCurrent(atSec) || !isValidRssi(rssi)) return
        val existing = ambient[address]
        if (existing == null) {
            if (ambient.size >= MAX_DEVICES_PER_BUCKET) {
                droppedDevices += 1
                return
            }
            ambient[address] = newSampleList(rssi)
            return
        }
        appendSample(existing, rssi)
    }

    /** A LinkUp peer identified by its `user_id` (16 hex chars), for the bench RSSI fits. */
    @Synchronized
    fun observePeer(idHex: String, rssi: Int, atSec: Double) {
        if (!isCurrent(atSec) || !isValidRssi(rssi)) return
        val existing = peers[idHex]
        if (existing == null) {
            peers[idHex] = newSampleList(rssi)
            return
        }
        appendSample(existing, rssi)
    }

    /** Drops the open bucket and its history (developer "reset" / clear). */
    @Synchronized
    fun reset() {
        currentEpoch = null
        ambient.clear()
        peers.clear()
        droppedDevices = 0
        closeSets.clear()
    }

    private fun isCurrent(atSec: Double): Boolean {
        val open = currentEpoch ?: return false
        return epochOf(atSec) == open
    }

    private fun newSampleList(rssi: Int): MutableList<Int> = ArrayList<Int>(4).also { it.add(rssi) }

    private fun appendSample(samples: MutableList<Int>, rssi: Int) {
        if (samples.size >= MAX_SAMPLES_PER_DEVICE) samples.removeAt(0)
        samples.add(rssi)
    }

    companion object {
        const val VERSION: Int = 1
        const val KIND: String = "cal_window"
        const val OS: String = "android"

        /** Raw RSSI close-ring threshold (docs/CALIBRATION_PLAN.md §2.1). */
        const val CLOSE_RING_DBM: Int = -70
        const val MAX_SAMPLES_PER_DEVICE: Int = 16
        const val MAX_DEVICES_PER_BUCKET: Int = 4096

        /** Sensible RSSI window (dBm): anything else is a scan artefact, not a measurement. */
        fun isValidRssi(rssi: Int): Boolean = rssi >= -127 && rssi < 0

        /** Nearest-rank 75th percentile: `sorted[ceil(0.75·n) − 1]`. Matches `tools/calibrate.py`. */
        fun p75(samples: List<Int>): Int? {
            if (samples.isEmpty()) return null
            val sorted = samples.sorted()
            val rank = ceil(0.75 * sorted.size).toInt()
            return sorted[max(0, rank - 1)]
        }
    }
}

/**
 * Append-only `cal-v1.jsonl` (5 MB cap). Like the iOS `CalibrationLogFile` it **stops writing** when
 * the next line would cross [maxBytes]; it never trims, so a shared log stays a clean, gap-free run of
 * complete records for `tools/calibrate.py`.
 */
class CalibrationLogStore(
    val file: File,
    val maxBytes: Long = MAX_BYTES,
) {
    /** @return true when the record was written, false when the cap or the filesystem refused it. */
    @Synchronized
    fun append(record: CalibrationWindowRecord): Boolean {
        val bytes = (record.toJsonLine() + "\n").toByteArray(Charsets.UTF_8)
        val existing = if (file.exists()) file.length() else 0L
        if (existing + bytes.size > maxBytes) {
            ensureExists()
            return false
        }
        file.parentFile?.mkdirs()
        return runCatching {
            FileOutputStream(file, true).use { out ->
                out.write(bytes)
                out.flush()
            }
            true
        }.getOrDefault(false)
    }

    @Synchronized
    fun ensureExists() {
        file.parentFile?.mkdirs()
        if (!file.exists()) file.createNewFile()
    }

    @Synchronized
    fun sizeBytes(): Long = if (file.exists()) file.length() else 0L

    @Synchronized
    fun lineCount(): Int {
        if (!file.exists() || file.length() == 0L) return 0
        var lines = 0
        runCatching {
            file.forEachLine(Charsets.UTF_8) { if (it.isNotBlank()) lines += 1 }
        }
        return lines
    }

    @Synchronized
    fun clear() {
        file.parentFile?.mkdirs()
        FileOutputStream(file, false).use { it.flush() }
    }

    companion object {
        const val FILE_NAME: String = "cal-v1.jsonl"
        const val MAX_BYTES: Long = 5L * 1024L * 1024L
    }
}
