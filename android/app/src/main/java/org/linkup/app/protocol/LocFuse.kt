package org.linkup.app.protocol

import kotlin.math.abs
import kotlin.math.sqrt

/**
 * LOC-FUSE Android port (`core/radar/fuse.mjs`, `docs/spec/LOC-FUSE.md`).
 *
 * One friend fix from up to three *methods*, redundant on purpose:
 * - A `ble`  — the friend's own GPS over BLE, RADAR-3 `LOC` (RADAR-6 TTL: 45 s)
 * - B `net`  — the same fix through the NET-LOC mailbox (RADAR-3 §NET TTL: 60 s)
 * - C `rssi` — finder-side walk-aperture estimate, [RssiEst] (TTL: 10 s)
 *
 * The final position is the weighted mean of the methods, but a method that lands where the others
 * do not is eliminated from that average (weighted median → outlier gate → one refinement pass).
 * `conflict = true` means fewer than two methods corroborate each other: the caller keeps the most
 * precise one and must present it as imprecise instead of pretending to be sure.
 *
 * Pure Kotlin, no Android types. Replays `core/radar/traces/fuse_vectors.json` exactly (see
 * `LocFuseTest`), and the r6 hand-off reuses [Radar6.plotR6] so the radar never grows a second
 * notion of "where the point is".
 */
object LocFuse {
    /** Outlier gate: a source is out when `dist(source, centre) > k * sqrt(acc_s^2 + acc_centre^2)`. */
    const val K = 2.5

    /** Per-method expiry (s), straight from the r6 contract (`RADAR6.peerFixTtlSec`). */
    const val TTL_BLE_SEC = Radar6.PEER_FIX_TTL_SEC // 45

    /** `RADAR3.netFixMaxAgeSec` — a NET-LOC mailbox fix lives 60 s. */
    const val TTL_NET_SEC = Radar3.NET_FIX_MAX_AGE_SEC // 60

    /** A finder-side RSSI estimate is a guess about a moving world: it expires fast. */
    const val TTL_RSSI_SEC = 10L

    /** A fix at most this far in the future is clock skew, not a bad source (`RADAR6.smoothWindowSec`). */
    const val FUTURE_TOLERANCE_SEC = Radar6.SMOOTH_WINDOW_SEC // 10

    const val SOURCE_BLE = "ble"
    const val SOURCE_NET = "net"
    const val SOURCE_RSSI = "rssi"

    /** TTL for [source], or null when the method is unknown (a future method never fuses blind). */
    fun ttlSec(source: String): Long? = when (source) {
        SOURCE_BLE -> TTL_BLE_SEC
        SOURCE_NET -> TTL_NET_SEC
        SOURCE_RSSI -> TTL_RSSI_SEC
        else -> null
    }

    /**
     * One method's fix. [at] is the **finder's receive clock** in seconds, the same timeline as the
     * `nowSec` passed to [fuseLocations].
     */
    data class Source(
        val source: String,
        val lat: Double,
        val lon: Double,
        val accM: Double,
        val at: Double,
    )

    /** Fused fix. [used] / [rejected] keep the input order so every port prints the same line. */
    data class Fused(
        val lat: Double,
        val lon: Double,
        val accM: Double,
        val used: List<String>,
        val rejected: List<String>,
        val conflict: Boolean,
    )

    /**
     * Fuses one friend's methods into a single fix, or null when no method is usable.
     *
     * Dropped silently: unknown method, non-finite field, `accM <= 0`, out-of-range coordinate,
     * `age > ttl`, `age < -FUTURE_TOLERANCE_SEC`, and a second entry of a method already seen
     * (the caller keeps each method's freshest fix; the first one wins).
     *
     * @param k overrides the outlier gate; non-finite or `<= 0` falls back to [K].
     */
    fun fuseLocations(sources: List<Source>?, nowSec: Double, k: Double? = null): Fused? {
        val gate = if (k != null && k.isFinite() && k > 0.0) k else K

        val valid = ArrayList<Source>(sources?.size ?: 0)
        for (s in sources.orEmpty()) {
            val ttl = ttlSec(s.source) ?: continue
            if (!s.lat.isFinite() || !s.lon.isFinite() || !s.accM.isFinite() || !s.at.isFinite()) continue
            if (s.accM <= 0.0 || abs(s.lat) > 90.0 || abs(s.lon) > 180.0) continue
            val age = nowSec - s.at
            if (age > ttl || age < -FUTURE_TOLERANCE_SEC) continue
            if (valid.any { it.source == s.source }) continue
            valid.add(s)
        }
        if (valid.isEmpty()) return null
        if (valid.size == 1) return combine(listOf(valid[0]), emptyList(), conflict = false)

        // Robust centre first (a weighted median ignores a far source by construction), then one
        // refinement pass on the kept set so the gate is measured from the consensus, not the cloud.
        var kept: List<Int> = valid.indices.toList()
        var rejected: List<Int> = emptyList()
        for (pass in 0 until 2) {
            val keptSources = kept.map { valid[it] }
            val centre = weightedCentre(keptSources)
            val accCentreM = centreAccuracyM(keptSources, centre)
            rejected = valid.indices.filter { idx ->
                kept.indexOf(idx) < 0 || isOutlier(valid[idx], centre, accCentreM, gate)
            }
            val next = valid.indices.filter { idx -> rejected.indexOf(idx) < 0 }
            if (next.size == kept.size) break
            kept = next
        }

        // Two contradictory methods (or three that agree with nobody): keep the more precise, flag it.
        if (kept.size < 2) {
            val winIdx = mostPreciseIndex(valid)
            val losers = valid.indices.filter { it != winIdx }.map { valid[it].source }
            return combine(listOf(valid[winIdx]), losers, conflict = true)
        }
        return combine(kept.map { valid[it] }, rejected.map { valid[it].source }, conflict = false)
    }

    /**
     * The r6 hand-off (`docs/spec/LOC-FUSE.md` §6): `plotR6` takes one peer fix, so it receives the
     * fused fix instead of only the BLE one. `rxAt = now` because the per-method TTLs were already
     * applied here and r6 must not re-apply a 45 s gate to a fused fix.
     */
    fun fusedPeerFix(fused: Fused?, nowSec: Long): Radar6.PeerFix? =
        fused?.let { Radar6.PeerFix(lat = it.lat, lon = it.lon, accuracyM = it.accM, rxAt = nowSec) }

    /** Result of [plotR6Fused]: the fused fix (null when nothing was usable) and its r6 plot. */
    data class FusedPlot(val fused: Fused?, val plot: Radar6Plot)

    /**
     * r6 with the fused fix: one call per friend per radar frame. `peerHistory` stays the **raw**
     * history (r6's 10 s smoothing is about a moving friend, not about which transport delivered
     * the fix). With no fused fix, r6 falls back to its "no direction" list exactly as today.
     */
    fun plotR6Fused(
        now: Long,
        own: Radar6.OwnFix?,
        sources: List<Source>?,
        ownHistory: List<Radar6.Fix> = emptyList(),
        peerHistory: List<Radar6.Fix> = emptyList(),
        rssiDistanceM: Double? = null,
        rangeM: Int? = null,
        peerMaxAgeSec: Long? = null,
        k: Double? = null,
        // RADAR-PRECISION F1/F2: passed straight through to r6; defaults keep every existing caller.
        rssiDbm: Double? = null,
        rssiAgeSec: Double? = null,
        rssiContradicted: Boolean? = null,
        headingAccuracyDeg: Double? = null,
    ): FusedPlot {
        val fused = fuseLocations(sources, now.toDouble(), k)
        val plot = Radar6.plotR6(
            now = now,
            own = own,
            peer = fusedPeerFix(fused, now),
            ownHistory = ownHistory,
            peerHistory = peerHistory,
            rssiDistanceM = rssiDistanceM,
            rangeM = rangeM,
            peerMaxAgeSec = peerMaxAgeSec ?: Radar6.PEER_FIX_TTL_SEC,
            rssiDbm = rssiDbm,
            rssiAgeSec = rssiAgeSec,
            rssiContradicted = rssiContradicted,
            headingAccuracyDeg = headingAccuracyDeg,
        )
        return FusedPlot(fused, plot)
    }

    // --- internals (port of fuse.mjs, kept private so the public contract stays §2–§4) ---

    private fun weight(accM: Double): Double = 1.0 / (accM * accM)

    /** First value whose cumulative weight reaches half of the total (standard weighted median). */
    private fun weightedMedian(values: List<Double>, weights: List<Double>): Double {
        val order = values.indices.sortedWith(
            compareBy<Int> { values[it] }.thenByDescending { weights[it] },
        )
        val half = order.sumOf { weights[it] } / 2.0
        var acc = 0.0
        for (idx in order) {
            acc += weights[idx]
            if (acc >= half) return values[idx]
        }
        return values[order.last()]
    }

    /** Marginal weighted median of the cloud: the robust centre, one axis at a time. */
    private fun weightedCentre(list: List<Source>): Pair<Double, Double> {
        val weights = list.map { weight(it.accM) }
        val lat = weightedMedian(list.map { it.lat }, weights)
        val lon = weightedMedian(list.map { it.lon }, weights)
        return lat to lon
    }

    /** The centre sits on (or next to) one of the inputs: its accuracy is the centre's own uncertainty. */
    private fun centreAccuracyM(list: List<Source>, centre: Pair<Double, Double>): Double {
        var best: Source? = null
        var bestD = Double.POSITIVE_INFINITY
        for (v in list) {
            val d = Radar3.haversineMeters(centre.first, centre.second, v.lat, v.lon)
            if (d < bestD || (d == bestD && best != null && v.accM < best!!.accM)) {
                best = v
                bestD = d
            }
        }
        return best?.accM ?: 0.0
    }

    private fun isOutlier(v: Source, centre: Pair<Double, Double>, accCentreM: Double, k: Double): Boolean {
        val d = Radar3.haversineMeters(centre.first, centre.second, v.lat, v.lon)
        return d > k * sqrt(v.accM * v.accM + accCentreM * accCentreM)
    }

    /** More precise wins; ties break on the method name so every port picks the same source. */
    private fun mostPreciseIndex(list: List<Source>): Int {
        val order = list.indices.sortedWith(compareBy<Int> { list[it].accM }.thenBy { list[it].source })
        return order.first()
    }

    /**
     * Final fix from the kept methods: weighted mean (`w = 1/acc^2`), with the combined accuracy
     * floored at the best single method — a mean of three correlated GPS fixes is not three times
     * more accurate than the best of them.
     */
    private fun combine(used: List<Source>, rejectedSources: List<String>, conflict: Boolean): Fused {
        val sumW = used.sumOf { weight(it.accM) }
        val lat = used.sumOf { it.lat * weight(it.accM) } / sumW
        val lon = used.sumOf { it.lon * weight(it.accM) } / sumW
        val combined = 1.0 / sqrt(sumW)
        val floor = used.minOf { it.accM }
        return Fused(
            lat = lat,
            lon = lon,
            accM = maxOf(combined, floor),
            used = used.map { it.source },
            rejected = rejectedSources,
            conflict = conflict,
        )
    }
}
