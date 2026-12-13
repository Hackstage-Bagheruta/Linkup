package org.linkup.app.protocol

import kotlin.math.floor
import kotlin.math.min
import org.linkup.app.signal.GeoMath

/**
 * LOC-RSSI-EST C2 body-turn buffer (Find mode only).
 *
 * The finder presses "Turn 360° to find the direction" and rotates once with the phone against the
 * chest. The service pushes one (heading, RSSI) pair per compass update here; the buffer is RAM
 * only, bounded and discarded after [windowSec] seconds. Once the estimator has enough samples and
 * angular coverage it returns a [RssiEst.TurnEstimate] — a bearing cone, never a lat/lon, so it can
 * never enter LOC-FUSE.
 *
 * Pure Kotlin (no Android, no service/UI calls) so the buffer/aging/gating rules are unit-tested.
 */
class Radar6TurnCapture(
    private val maxSamples: Int = 64,
    private val windowSec: Double = 20.0,
    private val sampleTarget: Int = 18,
) {
    /** Progress while a turn is running; [sampleTarget] is only a UI target, never an estimate gate. */
    data class Progress(val samples: Int, val targetSamples: Int, val coverageDeg: Double)

    private class Stamped(val atSec: Double, val headingDeg: Double, val rssiDbm: Double)

    private val samples = ArrayDeque<Stamped>()
    private var startedAtSec: Double? = null
    private var lastEstimate: RssiEst.TurnEstimate? = null

    val isActive: Boolean
        get() = startedAtSec != null

    /** Starts a fresh turn: drops the previous samples and cone. */
    @Synchronized
    fun start(atSec: Double) {
        samples.clear()
        lastEstimate = null
        startedAtSec = atSec
    }

    /** Stops sampling but keeps the last cone, so the UI can still show the result. */
    @Synchronized
    fun stop() {
        startedAtSec = null
        samples.clear()
    }

    /** Stops sampling and forgets the cone (Find session ended / transport stopped). */
    @Synchronized
    fun clear() {
        stop()
        lastEstimate = null
    }

    /** Records one compass/RSSI pair; returns false while inactive or for non-finite input. */
    @Synchronized
    fun add(headingDeg: Double, rssiDbm: Double, atSec: Double): Boolean {
        if (!isActive) return false
        if (!headingDeg.isFinite() || !rssiDbm.isFinite() || !atSec.isFinite()) return false
        prune(atSec)
        if (samples.size >= maxSamples) samples.removeFirst()
        samples.addLast(Stamped(atSec, headingDeg, rssiDbm))
        return true
    }

    /**
     * The current cone, or [lastEstimate] while a stopped turn still has a result. The estimator is
     * only called after the same sample/coverage gates it enforces itself; contrast/fit failures
     * keep returning the previous cone so a single noisy sector cannot erase the answer.
     */
    @Synchronized
    fun estimate(nowSec: Double): RssiEst.TurnEstimate? {
        if (!isActive) return lastEstimate
        prune(nowSec)
        if (samples.isEmpty()) {
            // The whole turn aged out of the 20 s window: the cone is stale, drop it.
            lastEstimate = null
            return null
        }
        val turnSamples = samples.map {
            RssiEst.TurnSample(headingDeg = it.headingDeg, rssiDbm = it.rssiDbm)
        }
        if (turnSamples.size < RssiEst.MIN_TURN_SAMPLES) return lastEstimate
        if (coverageDeg(turnSamples.map { it.headingDeg }) < RssiEst.MIN_TURN_COVERAGE_DEG) {
            return lastEstimate
        }
        RssiEst.estimateBearingFromTurn(turnSamples)?.let { lastEstimate = it }
        return lastEstimate
    }

    /** Progress while active, else null; [nowSec] prunes samples older than [windowSec]. */
    @Synchronized
    fun progress(nowSec: Double): Progress? {
        if (!isActive) return null
        prune(nowSec)
        return Progress(
            samples = samples.size,
            targetSamples = sampleTarget,
            coverageDeg = coverageDeg(samples.map { it.headingDeg }),
        )
    }

    private fun prune(nowSec: Double) {
        // A sample exactly windowSec old is outside the window ("older than the 20 s window").
        samples.removeAll { nowSec - it.atSec >= windowSec }
    }

    /** Distinct 30° sectors covered by [headings], matching [RssiEst]'s own binning. */
    private fun coverageDeg(headings: List<Double>): Double {
        if (headings.isEmpty()) return 0.0
        val sectorWidth = 360.0 / RssiEst.TURN_SECTOR_COUNT
        val sectors = headings.mapTo(HashSet()) { heading ->
            val deg = GeoMath.normalizeDeg(heading)
            min(RssiEst.TURN_SECTOR_COUNT - 1, floor(deg / sectorWidth).toInt())
        }
        return sectors.size * sectorWidth
    }
}
