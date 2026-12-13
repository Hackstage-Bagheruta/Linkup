package org.linkup.app.protocol

import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.sin
import kotlin.math.sqrt
import org.linkup.app.signal.GeoMath

/**
 * LOC-RSSI-EST Android port (`core/radar/rssi_est.mjs`, task `59fd3132`): method C of the
 * redundant location system, computed **on the finder's phone only** — nothing is sent anywhere.
 *
 * 1. [estimateFromWalk] — walk-aperture: the finder's BLE RSSI samples paired with the finder's own
 *    GPS track, run through a deterministic 2D Huber-weighted Bayesian grid posterior. Produces a
 *    `{lat, lon, accM}` that feeds [LocFuse] as source `rssi` (realistically 5–15 m).
 * 2. [estimateBearingFromTurn] — body-turn: the finder turns ~360° with the phone against the chest;
 *    body attenuation (10–20 dB) makes a cardioid `RSSI(θ) ≈ a0 + c·cosθ + s·sinθ` whose peak points
 *    at the friend. Produces a **bearing cone** (`bearingDeg ± spreadDeg`), never a lat/lon, so it
 *    stays a Find-mode hint and never enters the fusion.
 *
 * Deterministic and dependency-free (only the shared radar haversine/normalisation). Replays
 * `core/radar/traces/rssi_est_vectors.json` exactly (see `RssiEstTest`).
 */
object RssiEst {
    /** Frozen Earth radius matching RADAR-3 / RADAR-6 (`R = 6371000 m`). */
    const val EARTH_RADIUS_M = 6_371_000.0

    /** Default reference RSSI at 1.0 m (dBm); midpoint of Android (-56) and iOS (-60). */
    const val TX_POWER_DBM = -59.0

    /** Default outdoor/festival log-distance path-loss exponent. */
    const val PATH_LOSS_N = 2.4

    /** Expected RSSI measurement noise std-dev (dB) for likelihood weighting. */
    const val RSSI_SIGMA_DB = 4.5

    /** Huber transition threshold in multiples of sigma (down-weights body-shadow dips). */
    const val HUBER_K = 1.8

    /** Minimum paired RSSI samples required for walk-aperture estimation. */
    const val MIN_WALK_SAMPLES = 6

    /** Minimum finder track aperture (max pairwise distance in m) to avoid stationary collapse. */
    const val MIN_TRACK_APERTURE_M = 8.0

    /** Maximum time gap (s) when matching an RSSI sample to the finder's own GPS track. */
    const val MAX_SAMPLE_TRACK_GAP_SEC = 5.0

    /** Maximum age window (s) of walk samples relative to the newest paired sample. */
    const val MAX_WALK_WINDOW_SEC = 60.0

    /** Minimum and maximum reported walk-aperture accuracy (m). */
    const val MIN_ACC_M = 5.0
    const val MAX_ACC_M = 25.0

    /** Reject the estimate as too ambiguous if raw posterior uncertainty exceeds this (m). */
    const val MAX_AMBIGUOUS_ACC_M = 32.0

    /** Default assumed finder GPS accuracy (m) when a track point omits `accM`. */
    const val DEFAULT_OWN_ACC_M = 4.0

    /** Coarse and fine 2D grid step sizes (m). */
    const val COARSE_STEP_M = 2.0
    const val FINE_STEP_M = 0.5

    /** Minimum valid RSSI samples required for body-turn bearing estimation. */
    const val MIN_TURN_SAMPLES = 8

    /** Number of equal heading sectors (12 × 30° = 360°). */
    const val TURN_SECTOR_COUNT = 12

    /** Minimum heading coverage (deg) required for a valid body-turn (8 of 12 sectors). */
    const val MIN_TURN_COVERAGE_DEG = 240.0

    /** Minimum peak-to-trough sector RSSI contrast (dB) to accept a body-turn bearing. */
    const val MIN_TURN_CONTRAST_DB = 4.0

    /** Realistic body-turn bearing cone half-width bounds (deg). */
    const val MIN_SPREAD_DEG = 30.0
    const val MAX_SPREAD_DEG = 60.0

    /** Valid RSSI bounds (dBm). */
    const val MIN_VALID_RSSI_DBM = -127.0
    const val MAX_VALID_RSSI_DBM = 20.0

    private const val DEG_TO_RAD = Math.PI / 180.0
    private const val RAD_TO_DEG = 180.0 / Math.PI

    /**
     * One BLE RSSI reading taken while the finder walks. [atSec] is the local time on the same clock
     * as the own-track points.
     *
     * The JS reference reads untyped JSON and accepts `{t|at|tSec}` / `{rssi|rssiDbm}` aliases; the
     * Kotlin port takes typed values (the vector replay maps the aliases), so there is exactly one
     * time and one RSSI field per sample.
     */
    data class RssiSample(val atSec: Double, val rssiDbm: Double)

    /** One finder GPS fix; [accM] null means "assume [DEFAULT_OWN_ACC_M]". */
    data class OwnTrackPoint(val atSec: Double, val lat: Double, val lon: Double, val accM: Double? = null)

    /** One body-turn reading: the compass heading while [rssiDbm] was measured. */
    data class TurnSample(val headingDeg: Double, val rssiDbm: Double)

    /** Walk-aperture estimate of a quasi-static friend (method C). */
    data class WalkEstimate(
        val lat: Double,
        val lon: Double,
        val accM: Double,
        val samplesUsed: Int,
        val apertureM: Double,
    )

    /** Body-turn bearing cone. Deliberately has **no** lat/lon: a cone is not a fix. */
    data class TurnEstimate(
        val bearingDeg: Double,
        val spreadDeg: Double,
        val samplesUsed: Int,
        val coverageDeg: Double,
        val contrastDb: Double,
    )

    /** Optional overrides for [estimateFromWalk]; every value defaults to the frozen constant. */
    data class WalkOptions(
        val txPowerDbm: Double = TX_POWER_DBM,
        val pathLossN: Double = PATH_LOSS_N,
        val rssiSigmaDb: Double = RSSI_SIGMA_DB,
        val huberK: Double = HUBER_K,
        val minWalkSamples: Int = MIN_WALK_SAMPLES,
        val minTrackApertureM: Double = MIN_TRACK_APERTURE_M,
        val maxSampleTrackGapSec: Double = MAX_SAMPLE_TRACK_GAP_SEC,
        val maxWalkWindowSec: Double = MAX_WALK_WINDOW_SEC,
    )

    /** Optional overrides for [estimateBearingFromTurn]. */
    data class TurnOptions(
        val minTurnSamples: Int = MIN_TURN_SAMPLES,
        val turnSectorCount: Int = TURN_SECTOR_COUNT,
        val minTurnCoverageDeg: Double = MIN_TURN_COVERAGE_DEG,
        val minTurnContrastDb: Double = MIN_TURN_CONTRAST_DB,
    )

    /** Expected BLE RSSI (dBm) at [dMeters] under the log-distance path-loss model. */
    fun expectedRssiDbm(
        dMeters: Double,
        txPowerDbm: Double = TX_POWER_DBM,
        pathLossN: Double = PATH_LOSS_N,
    ): Double {
        val d = max(1.0, dMeters)
        return txPowerDbm - 10.0 * pathLossN * log10(d)
    }

    /**
     * Method C1 — walk-aperture RSSI localization.
     *
     * Returns null (never a guess) unless: at least [WalkOptions.minWalkSamples] samples pair with
     * the finder's track, the track has an aperture of at least [WalkOptions.minTrackApertureM], the
     * samples are within [WalkOptions.maxWalkWindowSec] of the newest one, and the posterior is less
     * ambiguous than [MAX_AMBIGUOUS_ACC_M].
     */
    fun estimateFromWalk(
        samples: List<RssiSample>?,
        ownTrack: List<OwnTrackPoint>?,
        opts: WalkOptions = WalkOptions(),
    ): WalkEstimate? {
        if (samples == null || ownTrack == null) return null

        val txPowerDbm = if (opts.txPowerDbm.isFinite()) opts.txPowerDbm else TX_POWER_DBM
        val pathLossN = if (opts.pathLossN.isFinite() && opts.pathLossN > 0) opts.pathLossN else PATH_LOSS_N
        val sigmaDb = if (opts.rssiSigmaDb.isFinite() && opts.rssiSigmaDb > 0) opts.rssiSigmaDb else RSSI_SIGMA_DB
        val huberK = if (opts.huberK.isFinite() && opts.huberK > 0) opts.huberK else HUBER_K
        val minSamples = opts.minWalkSamples
        val minApertureM = opts.minTrackApertureM
        val maxGapSec = opts.maxSampleTrackGapSec
        val maxWindowSec = opts.maxWalkWindowSec

        val cleanTrack = ArrayList<OwnTrackPoint>(ownTrack.size)
        for (p in ownTrack) {
            if (!p.atSec.isFinite() || !isValidCoord(p.lat, p.lon)) continue
            val accM = p.accM?.takeIf { it.isFinite() && it > 0.0 } ?: DEFAULT_OWN_ACC_M
            cleanTrack.add(OwnTrackPoint(p.atSec, p.lat, p.lon, accM))
        }
        if (cleanTrack.size < 2) return null
        val track = cleanTrack.sortedBy { it.atSec }

        val cleanSamples = ArrayList<RssiSample>(samples.size)
        for (s in samples) {
            if (!s.atSec.isFinite() || !isValidRssi(s.rssiDbm)) continue
            cleanSamples.add(s)
        }
        if (cleanSamples.size < minSamples) return null
        val ordered = cleanSamples.sortedBy { it.atSec }

        val pairedAll = ArrayList<Paired>()
        for (s in ordered) {
            val pos = interpolateTrack(track, s.atSec, maxGapSec) ?: continue
            pairedAll.add(Paired(s.atSec, s.rssiDbm, pos.lat, pos.lon, pos.accM ?: DEFAULT_OWN_ACC_M))
        }
        if (pairedAll.size < minSamples) return null

        val tNewest = pairedAll[pairedAll.size - 1].atSec
        val paired = pairedAll.filter { tNewest - it.atSec <= maxWindowSec }
        if (paired.size < minSamples) return null

        // Origin at the mean finder position.
        var lat0 = 0.0
        var lon0 = 0.0
        for (p in paired) {
            lat0 += p.lat
            lon0 += p.lon
        }
        lat0 /= paired.size
        lon0 /= paired.size

        val pts = paired.map { p ->
            val (x, y) = toLocalXY(p.lat, p.lon, lat0, lon0)
            Pt(x, y, p.rssiDbm, p.accM)
        }

        // Measure track aperture (maximum pairwise separation along the paired track).
        var apertureM = 0.0
        for (i in pts.indices) {
            for (j in i + 1 until pts.size) {
                val d = hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y)
                if (d > apertureM) apertureM = d
            }
        }
        if (apertureM < minApertureM) return null

        // Center search grid near the strongest-RSSI observations (friend is nearest there).
        val maxRssi = pts.maxOf { it.rssi }
        var anchorX = 0.0
        var anchorY = 0.0
        var anchorW = 0.0
        for (p in pts) {
            val w = exp((p.rssi - maxRssi) / 4.0)
            anchorX += w * p.x
            anchorY += w * p.y
            anchorW += w
        }
        anchorX /= anchorW
        anchorY /= anchorW

        // Rough maximum plausible range from the strongest RSSI, to size the grid cleanly.
        val estNearestD = 10.0.pow(max(0.0, (txPowerDbm - maxRssi) / (10.0 * pathLossN)))
        val halfSpan = clamp(maxOf(30.0, estNearestD * 1.8 + 15.0, apertureM * 0.8 + 15.0), 30.0, 80.0)

        // Coarse 2 m grid across the full neighbourhood -> captures bimodal uncertainty honestly.
        val coarse = evalGrid(pts, anchorX, anchorY, halfSpan, COARSE_STEP_M, txPowerDbm, pathLossN, sigmaDb, huberK)
        // Fine 0.5 m refinement around the coarse MAP cell for sub-metre centroid precision.
        val fine = evalGrid(pts, coarse.bestX, coarse.bestY, 4.0, FINE_STEP_M, txPowerDbm, pathLossN, sigmaDb, huberK)

        val ownAccMedian = median(pts.map { it.accM })
        // Combine the coarse global posterior spread (mirror ambiguity) with the finder's GPS accuracy.
        // Factor 1.25 calibrates the 2D RMS radius to ~85 % containment.
        val rawAccM = hypot(coarse.rmsM * 1.25, ownAccMedian)
        if (rawAccM > MAX_AMBIGUOUS_ACC_M) return null

        val accM = clamp(rawAccM, MIN_ACC_M, MAX_ACC_M)
        // Use the fine centroid when the posterior is unimodal; otherwise the coarse posterior mean.
        val useFine = hypot(fine.mx - coarse.mx, fine.my - coarse.my) <= max(6.0, coarse.rmsM)
        val fx = if (useFine) fine.mx else coarse.mx
        val fy = if (useFine) fine.my else coarse.my
        val (outLat, outLon) = fromLocalXY(fx, fy, lat0, lon0)

        return WalkEstimate(
            lat = outLat,
            lon = outLon,
            accM = accM,
            samplesUsed = paired.size,
            apertureM = apertureM,
        )
    }

    /**
     * Method C2 — body-turn RSSI bearing estimation.
     *
     * Returns a cone (`bearingDeg` 0..360, `spreadDeg` in [30, 60]) or null when coverage
     * ([TurnOptions.minTurnCoverageDeg]) or peak-to-trough contrast
     * ([TurnOptions.minTurnContrastDb]) is insufficient. Never returns lat/lon.
     */
    fun estimateBearingFromTurn(
        samples: List<TurnSample>?,
        opts: TurnOptions = TurnOptions(),
    ): TurnEstimate? {
        if (samples == null) return null

        val minSamples = opts.minTurnSamples
        val sectorCount = opts.turnSectorCount
        val minCoverageDeg = opts.minTurnCoverageDeg
        val minContrastDb = opts.minTurnContrastDb

        val clean = ArrayList<TurnSample>(samples.size)
        for (s in samples) {
            if (!s.headingDeg.isFinite() || !isValidRssi(s.rssiDbm)) continue
            clean.add(TurnSample(GeoMath.normalizeDeg(s.headingDeg), s.rssiDbm))
        }
        if (clean.size < minSamples) return null

        // Equal angular sectors with a per-sector median, so an uneven turning speed cannot bias the fit.
        val sectorWidth = 360.0 / sectorCount
        val buckets = List(sectorCount) { ArrayList<Double>() }
        for (s in clean) {
            val idx = min(sectorCount - 1, floor(s.headingDeg / sectorWidth).toInt())
            buckets[idx].add(s.rssiDbm)
        }

        val sectorRad = ArrayList<Double>()
        val sectorRssi = ArrayList<Double>()
        for (i in 0 until sectorCount) {
            if (buckets[i].isEmpty()) continue
            val centerDeg = (i + 0.5) * sectorWidth
            sectorRad.add(centerDeg * DEG_TO_RAD)
            sectorRssi.add(median(buckets[i]))
        }

        val coverageDeg = sectorRad.size * sectorWidth
        if (coverageDeg < minCoverageDeg || sectorRad.size < 4) return null

        var minR = Double.POSITIVE_INFINITY
        var maxR = Double.NEGATIVE_INFINITY
        for (r in sectorRssi) {
            if (r < minR) minR = r
            if (r > maxR) maxR = r
        }
        val contrastDb = maxR - minR
        if (contrastDb < minContrastDb) return null

        // Exact 3×3 normal equations for r_k ≈ a0 + c·cos(θ_k) + s·sin(θ_k).
        val m = sectorRad.size
        var sumC = 0.0
        var sumS = 0.0
        var sumCC = 0.0
        var sumSS = 0.0
        var sumCS = 0.0
        var sumR = 0.0
        var sumRC = 0.0
        var sumRS = 0.0
        for (i in 0 until m) {
            val c = cos(sectorRad[i])
            val s = sin(sectorRad[i])
            sumC += c
            sumS += s
            sumCC += c * c
            sumSS += s * s
            sumCS += c * s
            sumR += sectorRssi[i]
            sumRC += sectorRssi[i] * c
            sumRS += sectorRssi[i] * s
        }

        val sol = solve3x3(
            arrayOf(
                doubleArrayOf(m.toDouble(), sumC, sumS),
                doubleArrayOf(sumC, sumCC, sumCS),
                doubleArrayOf(sumS, sumCS, sumSS),
            ),
            doubleArrayOf(sumR, sumRC, sumRS),
        ) ?: return null

        val a0 = sol[0]
        val cCoef = sol[1]
        val sCoef = sol[2]
        val amp = hypot(cCoef, sCoef)
        if (!amp.isFinite() || amp < minContrastDb * 0.25) return null

        val bearingDeg = GeoMath.normalizeDeg(atan2(sCoef, cCoef) * RAD_TO_DEG)

        // Residual RMS of the cardioid fit -> maps SNR monotonically into the [30°, 60°] cone half-width.
        var sqErr = 0.0
        for (i in 0 until m) {
            val pred = a0 + cCoef * cos(sectorRad[i]) + sCoef * sin(sectorRad[i])
            val err = sectorRssi[i] - pred
            sqErr += err * err
        }
        val resRms = sqrt(sqErr / m)
        val snr = amp / max(1.0, resRms)
        val spreadDeg = clamp(
            MIN_SPREAD_DEG + (MAX_SPREAD_DEG - MIN_SPREAD_DEG) / (1.0 + max(0.0, snr - 0.5)),
            MIN_SPREAD_DEG,
            MAX_SPREAD_DEG,
        )

        return TurnEstimate(
            bearingDeg = bearingDeg,
            spreadDeg = spreadDeg,
            samplesUsed = clean.size,
            coverageDeg = coverageDeg,
            contrastDb = contrastDb,
        )
    }

    /** Formats a walk estimate as LOC-FUSE source C (`source = "rssi"`) at [atSec]. */
    fun toFuseSource(estimate: WalkEstimate?, atSec: Double): LocFuse.Source? =
        estimate?.let { LocFuse.Source(LocFuse.SOURCE_RSSI, it.lat, it.lon, it.accM, atSec) }

    // --- internals ---

    private class Paired(
        val atSec: Double,
        val rssiDbm: Double,
        val lat: Double,
        val lon: Double,
        val accM: Double,
    )

    private class Pt(val x: Double, val y: Double, val rssi: Double, val accM: Double)

    private class GridResult(
        val mx: Double,
        val my: Double,
        val bestX: Double,
        val bestY: Double,
        val rmsM: Double,
    )

    /**
     * One Huber-weighted Bayesian grid pass: posterior weights `exp(ll - maxLl)` over a square grid,
     * returning the posterior mean plus the MAP cell (the fine pass re-centres on it).
     */
    private fun evalGrid(
        pts: List<Pt>,
        cx: Double,
        cy: Double,
        half: Double,
        step: Double,
        txPowerDbm: Double,
        pathLossN: Double,
        sigmaDb: Double,
        huberK: Double,
    ): GridResult {
        val steps = Math.round((2 * half) / step).toInt()
        val count = (steps + 1) * (steps + 1)
        val xs = DoubleArray(count)
        val ys = DoubleArray(count)
        val lls = DoubleArray(count)
        var maxLL = Double.NEGATIVE_INFINITY
        var n = 0
        for (ix in 0..steps) {
            val gx = cx - half + ix * step
            for (iy in 0..steps) {
                val gy = cy - half + iy * step
                var ll = 0.0
                for (p in pts) {
                    val d = hypot(gx - p.x, gy - p.y)
                    val pred = expectedRssiDbm(d, txPowerDbm, pathLossN)
                    ll += huberLogLikelihood(p.rssi - pred, sigmaDb, huberK)
                }
                if (ll > maxLL) maxLL = ll
                xs[n] = gx
                ys[n] = gy
                lls[n] = ll
                n += 1
            }
        }

        var sumW = 0.0
        var mx = 0.0
        var my = 0.0
        var bestIdx = 0
        for (i in 0 until n) {
            // JS takes the LAST cell that ties on the maximum (===) as the MAP cell.
            if (lls[i] == maxLL) bestIdx = i
            val w = exp(lls[i] - maxLL)
            sumW += w
            mx += w * xs[i]
            my += w * ys[i]
        }
        mx /= sumW
        my /= sumW

        var varR = 0.0
        for (i in 0 until n) {
            val w = exp(lls[i] - maxLL)
            val dx = xs[i] - mx
            val dy = ys[i] - my
            varR += w * (dx * dx + dy * dy)
        }
        val rmsM = sqrt(varR / sumW)
        return GridResult(mx = mx, my = my, bestX = xs[bestIdx], bestY = ys[bestIdx], rmsM = rmsM)
    }

    /**
     * Huber-robust negative log-likelihood for residual [residualDb] = measured − predicted:
     * quadratic inside `k·sigma`, linear beyond, so occasional −15 dB body-shadow dips do not pull
     * the position estimate off target.
     */
    private fun huberLogLikelihood(residualDb: Double, sigmaDb: Double, k: Double): Double {
        val u = abs(residualDb) / sigmaDb
        if (u <= k) return -0.5 * u * u
        return -k * (u - 0.5 * k)
    }

    /** Local flat-Earth projection (East x, North y in metres) around `(lat0, lon0)`. */
    private fun toLocalXY(lat: Double, lon: Double, lat0: Double, lon0: Double): Pair<Double, Double> {
        val cosLat0 = cos(lat0 * DEG_TO_RAD)
        val x = (lon - lon0) * DEG_TO_RAD * EARTH_RADIUS_M * cosLat0
        val y = (lat - lat0) * DEG_TO_RAD * EARTH_RADIUS_M
        return x to y
    }

    private fun fromLocalXY(x: Double, y: Double, lat0: Double, lon0: Double): Pair<Double, Double> {
        val cosLat0 = max(1e-6, cos(lat0 * DEG_TO_RAD))
        val lat = lat0 + (y / EARTH_RADIUS_M) * RAD_TO_DEG
        val lon = lon0 + (x / (EARTH_RADIUS_M * cosLat0)) * RAD_TO_DEG
        return lat to lon
    }

    /**
     * Interpolates the finder's position from a time-sorted [track] at [t].
     * Returns null when [t] is more than [maxGapSec] from the nearest track point.
     */
    private fun interpolateTrack(track: List<OwnTrackPoint>, t: Double, maxGapSec: Double): OwnTrackPoint? {
        val n = track.size
        if (n == 0) return null
        if (t <= track[0].atSec) {
            return if (track[0].atSec - t <= maxGapSec) track[0] else null
        }
        if (t >= track[n - 1].atSec) {
            return if (t - track[n - 1].atSec <= maxGapSec) track[n - 1] else null
        }
        // Largest index `lo` with track[lo].atSec <= t.
        var lo = 0
        var hi = n - 1
        while (lo + 1 < hi) {
            val mid = (lo + hi) / 2
            if (track[mid].atSec <= t) lo = mid else hi = mid
        }
        val a = track[lo]
        val b = track[hi]
        val dt = b.atSec - a.atSec
        if (dt <= 0.0) return a
        val gap = min(t - a.atSec, b.atSec - t)
        if (gap > maxGapSec) return null
        val alpha = (t - a.atSec) / dt
        val accA = a.accM ?: DEFAULT_OWN_ACC_M
        val accB = b.accM ?: DEFAULT_OWN_ACC_M
        return OwnTrackPoint(
            atSec = t,
            lat = a.lat + alpha * (b.lat - a.lat),
            lon = a.lon + alpha * (b.lon - a.lon),
            accM = accA + alpha * (accB - accA),
        )
    }

    /** Gauss-Jordan with partial pivoting on a 3×3 system; null when singular (like the JS reference). */
    private fun solve3x3(mat: Array<DoubleArray>, rhs: DoubleArray): DoubleArray? {
        val a = Array(3) { i -> doubleArrayOf(mat[i][0], mat[i][1], mat[i][2], rhs[i]) }
        for (col in 0 until 3) {
            var pivot = col
            for (r in col + 1 until 3) {
                if (abs(a[r][col]) > abs(a[pivot][col])) pivot = r
            }
            if (abs(a[pivot][col]) < 1e-10) return null
            if (pivot != col) {
                val tmp = a[col]
                a[col] = a[pivot]
                a[pivot] = tmp
            }
            val div = a[col][col]
            for (k in col until 4) a[col][k] /= div
            for (r in 0 until 3) {
                if (r == col) continue
                val factor = a[r][col]
                for (k in col until 4) a[r][k] -= factor * a[col][k]
            }
        }
        return doubleArrayOf(a[0][3], a[1][3], a[2][3])
    }

    private fun median(values: List<Double>): Double {
        val sorted = values.sorted()
        val m = sorted.size / 2
        return if (sorted.size % 2 == 1) sorted[m] else 0.5 * (sorted[m - 1] + sorted[m])
    }

    private fun isValidRssi(r: Double): Boolean =
        r.isFinite() && r >= MIN_VALID_RSSI_DBM && r <= MAX_VALID_RSSI_DBM

    private fun isValidCoord(lat: Double, lon: Double): Boolean =
        lat.isFinite() && lon.isFinite() && lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0

    private fun clamp(v: Double, lo: Double, hi: Double): Double = max(lo, min(hi, v))
}
