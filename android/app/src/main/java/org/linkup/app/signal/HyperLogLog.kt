package org.linkup.app.signal

import kotlin.math.ln
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * HyperLogLog (64-bit) passive BLE crowd estimator & per-stage aggregator.
 * Bit-exact Kotlin port of core/signal/hll.mjs:
 * - FNV-1a 64-bit + SplitMix64 finalizer (golden hash64("AA:BB:CC:DD:EE:FF") == 0xaf8dd0b76162d85fUL)
 * - Default precision p=11 -> m=2048 registers = 2048 B RAM / 2049 B serialized
 * - Pure deterministic math, zero ML.
 */
enum class CrowdLevel {
    LOW,
    MODERATE,
    HIGH,
    PACKED,
}

data class CrowdThresholds(
    val moderate: Int = 50,
    val high: Int = 250,
    val packed: Int = 1000,
)

data class StageCrowdEstimate(
    val stageId: String,
    val estimatedCount: Int,
    val crowdLevel: CrowdLevel,
    val memoryBytes: Int,
)

data class TotalCrowdEstimate(
    val estimatedCount: Int,
    val crowdLevel: CrowdLevel,
    val stageCount: Int,
    val totalMemoryBytes: Int,
)

object HllHash {
    const val DEFAULT_PRECISION = 11
    val DEFAULT_THRESHOLDS = CrowdThresholds()

    private const val FNV1A_64_OFFSET: ULong = 0xcbf29ce484222325UL
    private const val FNV1A_64_PRIME: ULong = 0x100000001b3UL
    private const val SPLITMIX_C1: ULong = 0xbf58476d1ce4e5b9UL
    private const val SPLITMIX_C2: ULong = 0x94d049bb133111ebUL

    fun normalizeBleAddress(deviceAddr: String): ByteArray {
        val trimmed = deviceAddr.trim()
        require(trimmed.isNotEmpty()) { "deviceAddr string must not be empty" }
        val sb = StringBuilder(trimmed.length)
        for (ch in trimmed) {
            if (ch != ':' && ch != '-') {
                sb.append(ch.uppercaseChar())
            }
        }
        val canonical = sb.toString()
        val out = ByteArray(canonical.length)
        for (i in canonical.indices) {
            out[i] = (canonical[i].code and 0xFF).toByte()
        }
        return out
    }

    fun normalizeBleAddress(deviceAddr: ByteArray): ByteArray {
        require(deviceAddr.isNotEmpty()) { "deviceAddr byte array must not be empty" }
        return deviceAddr
    }

    /**
     * Exact FNV-1a 64-bit + SplitMix64 finalizer matching core/signal/hll.mjs.
     */
    fun hash64(bytes: ByteArray): ULong {
        var h = FNV1A_64_OFFSET
        for (b in bytes) {
            h = h xor (b.toUByte().toULong())
            h *= FNV1A_64_PRIME
        }
        h = h xor (h shr 30)
        h *= SPLITMIX_C1
        h = h xor (h shr 27)
        h *= SPLITMIX_C2
        h = h xor (h shr 31)
        return h
    }

    fun rho64(value: ULong, width: Int): Int {
        if (value == 0UL) return width + 1
        var clz = 0
        for (bit in (width - 1) downTo 0) {
            if (((value shr bit) and 1UL) != 0UL) break
            clz += 1
        }
        return clz + 1
    }

    fun classifyCrowdLevel(
        estimatedCount: Double,
        thresholds: CrowdThresholds = DEFAULT_THRESHOLDS,
    ): CrowdLevel {
        require(estimatedCount.isFinite() && estimatedCount >= 0.0) {
            "estimatedCount must be finite and >= 0, got $estimatedCount"
        }
        return when {
            estimatedCount >= thresholds.packed -> CrowdLevel.PACKED
            estimatedCount >= thresholds.high -> CrowdLevel.HIGH
            estimatedCount >= thresholds.moderate -> CrowdLevel.MODERATE
            else -> CrowdLevel.LOW
        }
    }

    internal fun alphaForM(m: Int): Double = when (m) {
        16 -> 0.673
        32 -> 0.697
        64 -> 0.709
        else -> 0.7213 / (1.0 + 1.079 / m.toDouble())
    }
}

class HyperLogLog(
    val precision: Int = HllHash.DEFAULT_PRECISION,
) {
    val m: Int
    private val registers: ByteArray

    init {
        require(precision in 4..16) { "precision must be in [4, 16], got $precision" }
        m = 1 shl precision
        registers = ByteArray(m)
    }

    fun memoryBytes(): Int = registers.size

    fun serializedBytes(): Int = 1 + registers.size

    fun theoreticalStandardError(): Double = 1.04 / sqrt(m.toDouble())

    @Synchronized
    fun registersCopy(): ByteArray = registers.copyOf()

    @Synchronized
    fun reset() {
        registers.fill(0)
    }

    @Synchronized
    fun add(deviceAddr: String) {
        addBytes(HllHash.normalizeBleAddress(deviceAddr))
    }

    @Synchronized
    fun add(deviceAddr: ByteArray) {
        addBytes(HllHash.normalizeBleAddress(deviceAddr))
    }

    private fun addBytes(bytes: ByteArray) {
        val h = HllHash.hash64(bytes)
        val shift = 64 - precision
        val idx = (h shr shift).toInt()
        val remMask = (1UL shl shift) - 1UL
        val w = h and remMask
        val rank = HllHash.rho64(w, shift)
        val cur = registers[idx].toInt() and 0xFF
        if (rank > cur) {
            registers[idx] = rank.toByte()
        }
    }

    @Synchronized
    fun merge(other: HyperLogLog) {
        require(other.precision == precision) {
            "precision mismatch: cannot merge p=${other.precision} into p=$precision"
        }
        val otherRegs = other.registersCopy()
        for (i in 0 until m) {
            val o = otherRegs[i].toInt() and 0xFF
            val c = registers[i].toInt() and 0xFF
            if (o > c) {
                registers[i] = o.toByte()
            }
        }
    }

    @Synchronized
    fun estimate(): Double {
        var invSum = 0.0
        var zeroCount = 0
        for (i in 0 until m) {
            val r = registers[i].toInt() and 0xFF
            if (r == 0) zeroCount += 1
            invSum += 2.0.pow(-r.toDouble())
        }
        val alpha = HllHash.alphaForM(m)
        val rawEstimate = (alpha * m.toDouble() * m.toDouble()) / invSum
        if (rawEstimate <= 2.5 * m.toDouble() && zeroCount > 0) {
            return m.toDouble() * ln(m.toDouble() / zeroCount.toDouble())
        }
        return rawEstimate
    }

    @Synchronized
    fun toBytes(): ByteArray {
        val out = ByteArray(1 + m)
        out[0] = precision.toByte()
        System.arraycopy(registers, 0, out, 1, m)
        return out
    }

    companion object {
        fun fromBytes(bytes: ByteArray): HyperLogLog {
            require(bytes.size >= 17) { "invalid serialized HyperLogLog buffer" }
            val precision = bytes[0].toInt() and 0xFF
            val hll = HyperLogLog(precision)
            require(bytes.size == 1 + hll.m) {
                "expected ${1 + hll.m} bytes for precision $precision, got ${bytes.size}"
            }
            System.arraycopy(bytes, 1, hll.registers, 0, hll.m)
            return hll
        }
    }
}

class StageCrowdAggregator(
    val precision: Int = HllHash.DEFAULT_PRECISION,
    val thresholds: CrowdThresholds = HllHash.DEFAULT_THRESHOLDS,
) {
    private val stages = LinkedHashMap<String, HyperLogLog>()

    @Synchronized
    fun getOrCreateStage(stageId: String): HyperLogLog {
        require(stageId.isNotBlank()) { "stageId must be a non-empty string" }
        return stages.getOrPut(stageId) { HyperLogLog(precision) }
    }

    @Synchronized
    fun observe(stageId: String, deviceAddr: String) {
        getOrCreateStage(stageId).add(deviceAddr)
    }

    @Synchronized
    fun observe(stageId: String, deviceAddr: ByteArray) {
        getOrCreateStage(stageId).add(deviceAddr)
    }

    @Synchronized
    fun mergeStageSketch(stageId: String, sketch: HyperLogLog) {
        getOrCreateStage(stageId).merge(sketch)
    }

    @Synchronized
    fun resetAll() {
        stages.clear()
    }

    @Synchronized
    fun estimateStage(stageId: String): StageCrowdEstimate {
        val sketch = stages[stageId] ?: return StageCrowdEstimate(
            stageId = stageId,
            estimatedCount = 0,
            crowdLevel = HllHash.classifyCrowdLevel(0.0, thresholds),
            memoryBytes = 0,
        )
        val estimated = sketch.estimate().roundToInt()
        return StageCrowdEstimate(
            stageId = stageId,
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            memoryBytes = sketch.memoryBytes(),
        )
    }

    @Synchronized
    fun estimateAllStages(): List<StageCrowdEstimate> =
        stages.keys.sorted().map { estimateStage(it) }

    @Synchronized
    fun estimateTotalUnique(): TotalCrowdEstimate {
        val union = HyperLogLog(precision)
        var totalMem = 0
        for (sketch in stages.values) {
            union.merge(sketch)
            totalMem += sketch.memoryBytes()
        }
        val estimated = union.estimate().roundToInt()
        return TotalCrowdEstimate(
            estimatedCount = estimated,
            crowdLevel = HllHash.classifyCrowdLevel(estimated.toDouble(), thresholds),
            stageCount = stages.size,
            totalMemoryBytes = totalMem,
        )
    }
}
