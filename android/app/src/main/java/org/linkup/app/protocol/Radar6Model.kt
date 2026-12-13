package org.linkup.app.protocol

import kotlin.math.max
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * RADAR-6 r6 Android pure model: a paired friend with a GPS fix is ALWAYS a point with a
 * translucent uncertainty halo around the POINT; friends without a GPS fix go to the
 * "Nearby, no direction" list. Replaces the r5 ring/wedge for GPS.
 *
 * Mirrors `core/radar/radar.mjs` (RADAR6, smoothFixes, pickRangeM, plotR6) and the shared
 * `core/radar/traces/radar6_vectors.json` exactly; no Android types. Haversine/bearing math is
 * shared with [Radar3] so r3 and r6 can never disagree about the same two coordinates.
 */
object Radar6 {
    /** Weighted-fix window for smoothing (s). */
    const val SMOOTH_WINDOW_SEC = 10L

    /** A jump larger than this many accuracies means "moving": reset the history. */
    const val RESET_JUMP_FACTOR = 3.0

    /** Radar zoom levels (m), nearest containing the closest friend. */
    val RANGES_M: List<Int> = listOf(25, 50, 100, 250)

    /** BLE LOC fix TTL (s) — the caller also gates NET at 60 s. */
    const val PEER_FIX_TTL_SEC = 45L

    /** Find mode (§Find, no wire change): last FLAG_REQ <= 3 s old -> answer every 2 s. */
    // Phase 2: used by senderDecision lastReqAt wiring.
    const val FIND_REQ_MAX_AGE_SEC = 3L
    // Phase 2: used by senderDecision lastReqAt wiring (2 s floor while a REQ is fresh).
    const val FIND_MIN_TX_INTERVAL_SEC = 2L

    /**
     * RADAR-PRECISION F1 (5151407c, LOC-FUSE §9): an RSSI at most this old (s, finder clock) may
     * contradict GPS. This is the only survivor of the LOC-FAR single cut (§8): the -65 dBm
     * threshold and the 10 m guard are gone, because one cut flapped 27-54 times an hour on the
     * Halo log and handed control back to the wrong GPS between -65 and -80 dBm.
     */
    const val CLOSE_RSSI_MAX_AGE_SEC = 10.0

    /**
     * F1 upper bound `dMax(r) = 10^((tx - r + margin) / (10 * nMin))`: RSSI is an upper bound on
     * distance, not an estimate. `tx` is deliberately NOT CAL-2's per-platform tx (Android -56,
     * iOS -60): the bound covers the whole spread, so it cannot drift when CAL-2 is recalibrated.
     */
    const val RSSI_BOUND_TX_DBM = -59.0

    /** F1: the lowest path-loss exponent seen indoors (corridor waveguide). */
    const val RSSI_BOUND_N_MIN = 1.6

    /** F1: constructive-multipath margin; a -56 dBm Android sender sits 3 dB inside the bound. */
    const val RSSI_BOUND_MARGIN_DB = 6.0

    /** F1 hysteresis: enter "RSSI contradicts GPS" after this many consecutive contradicted ticks. */
    const val CONTRADICT_ENTER_TICKS = 2

    /** F1 hysteresis: leave only after this many seconds without a contradiction. */
    const val CONTRADICT_EXIT_SEC = 10.0

    /** F2: a GPS bearing needs both smoothed accuracies at most this (m). */
    const val BEARING_MAX_ACCURACY_M = 20.0

    /** F2: ... and a compass heading accuracy inside 0..this (deg); unknown counts as usable. */
    const val COMPASS_MAX_ACCURACY_DEG = 45.0

    /** F3: an RSSI distance below this (m) is never printed as a number ("close by"). */
    const val RSSI_NUMBER_MIN_M = 5.0

    /** LOG-v1 `radar_plot` (LOC-FUSE §8): metres buckets, inclusive upper bounds. */
    val LOG_METER_BOUNDS = listOf(2.0, 5.0, 10.0, 20.0, 50.0, 100.0, 250.0)
    val LOG_METER_LABELS = listOf("le2", "le5", "le10", "le20", "le50", "le100", "le250", "gt250")

    /** LOG-v1 `radar_plot`: RSSI buckets, strict lower bounds, strongest first. */
    val LOG_RSSI_BOUNDS = listOf(-55.0, -65.0, -75.0)
    val LOG_RSSI_LABELS = listOf("gt55", "gt65", "gt75", "le75")

    /** At most one `radar_plot` per friend per this many seconds, unless the detail changes. */
    const val LOG_MIN_INTERVAL_SEC = 30L

    /** One position sample; [at] is local seconds (receive clock). */
    data class Fix(val lat: Double, val lon: Double, val accuracyM: Double, val at: Long)

    data class SmoothedFix(
        val lat: Double,
        val lon: Double,
        val accuracyM: Double,
        val samples: Int,
        val reset: Boolean,
    )

    /** Current own fix; [age] is seconds since the GPS reading. */
    data class OwnFix(val lat: Double, val lon: Double, val accuracyM: Double, val age: Long)

    /**
     * Current peer fix; [rxAt] is the local receive time in seconds. When it is null the newest
     * [plotR6] `peerHistory` stamp is used instead, and the fix is rejected if the history has no
     * timestamped fix either (a stamp-less fix must still age).
     */
    data class PeerFix(
        val lat: Double,
        val lon: Double,
        val accuracyM: Double,
        val rxAt: Long? = null,
    )

    /**
     * Smooths a fix history into one weighted position (r6 §3).
     * Weight = 1/acc^2. Only fixes with `age in [-windowSec, maxAgeSec]` are usable, and only
     * those from the last [windowSec] before the NEWEST fix are averaged: the newest fix always
     * counts while it is within its TTL (45 s BLE peer, 60 s NET, 10 s own), so a 30 s
     * proximity-cadence fix never flickers into the no-GPS list.
     * A jump > 3 x the incoming accuracy, measured against the PREVIOUS ACCEPTED fix (not the running
     * mean), resets the accumulator (the friend is moving); fixes discarded by a reset do not count
     * towards [SmoothedFix.samples].
     * GPS errors over 10 s are correlated, so the result never claims better accuracy than the
     * newest fix (correlated-error floor: five 10 m fixes stay 10 m, not 4.5 m).
     */
    fun smoothFixes(
        fixes: List<Fix>,
        nowSec: Long,
        maxAgeSec: Long = PEER_FIX_TTL_SEC,
        windowSec: Long = SMOOTH_WINDOW_SEC,
    ): SmoothedFix? {
        val usable = fixes
            .filter {
                it.lat.isFinite() && it.lon.isFinite() &&
                    it.accuracyM.isFinite() && it.accuracyM > 0.0
            }
            .filter {
                val age = nowSec - it.at
                age >= -windowSec && age <= maxAgeSec
            }
            .sortedBy { it.at }
        if (usable.isEmpty()) return null

        // Only fixes from the last `windowSec` before the newest one are averaged.
        val latestAt = usable.last().at
        val recent = usable.filter { it.at >= latestAt - windowSec }

        var sumW = 0.0
        var sumLat = 0.0
        var sumLon = 0.0
        var samples = 0
        var reset = false
        var anchor: Fix? = null // previous ACCEPTED fix, not the running weighted mean
        for (f in recent) {
            val previous = anchor
            if (previous != null) {
                val jump = Radar3.haversineMeters(previous.lat, previous.lon, f.lat, f.lon)
                if (jump > RESET_JUMP_FACTOR * f.accuracyM) {
                    sumW = 0.0
                    sumLat = 0.0
                    sumLon = 0.0
                    samples = 0
                    reset = true
                }
            }
            val w = 1.0 / (f.accuracyM * f.accuracyM)
            sumW += w
            sumLat += w * f.lat
            sumLon += w * f.lon
            samples += 1
            anchor = f
        }
        if (!(sumW > 0.0)) return null
        return SmoothedFix(
            lat = sumLat / sumW,
            lon = sumLon / sumW,
            accuracyM = max(1.0 / sqrt(sumW), recent.last().accuracyM),
            samples = samples,
            reset = reset,
        )
    }

    /** r6 §5: nearest radar range (25/50/100/250 m) that contains the closest keyed friend. */
    fun pickRangeM(closestDistanceM: Double?): Int {
        if (closestDistanceM == null || !closestDistanceM.isFinite() || closestDistanceM <= 0.0) {
            return RANGES_M.first()
        }
        for (r in RANGES_M) {
            if (closestDistanceM <= r) return r
        }
        return RANGES_M.last()
    }

    /** Newest usable `at` in a fix history, or null when the history has no timestamped fix. */
    private fun newestFixAt(history: List<Fix>): Long? = history.maxOfOrNull { it.at }

    /**
     * r6 §1/§2/§4/§5: point + halo, or a "Nearby, no direction" list entry without GPS.
     * [peerMaxAgeSec] is 45 s for BLE and 60 s for a NET-LOC mailbox fix (caller picks); a [peer]
     * without [PeerFix.rxAt] ages on the newest [peerHistory] stamp and is rejected without one.
     */
    fun plotR6(
        now: Long,
        own: OwnFix?,
        peer: PeerFix?,
        ownHistory: List<Fix> = emptyList(),
        peerHistory: List<Fix> = emptyList(),
        rssiDistanceM: Double? = null,
        rangeM: Int? = null,
        peerMaxAgeSec: Long = PEER_FIX_TTL_SEC,
        rssiDbm: Double? = null,
        rssiAgeSec: Double? = null,
        rssiContradicted: Boolean? = null,
        headingAccuracyDeg: Double? = null,
    ): Radar6Plot {
        val ownOk = own != null &&
            own.lat.isFinite() && own.lon.isFinite() &&
            own.accuracyM.isFinite() && own.accuracyM > 0.0 &&
            own.age in 0..Radar3.OWN_FIX_MAX_AGE_SEC
        // A peer fix with no rxAt must still AGE: use the newest history stamp, else reject the fix.
        // Falling back to `now` would keep a timestamp-less fix on the radar for ever.
        val peerAt = peer?.let { it.rxAt ?: newestFixAt(peerHistory) }
        val peerOk = peer != null &&
            peer.lat.isFinite() && peer.lon.isFinite() &&
            peer.accuracyM.isFinite() && peer.accuracyM > 0.0 &&
            peerAt != null &&
            now - peerAt >= -SMOOTH_WINDOW_SEC && now - peerAt <= peerMaxAgeSec

        if (ownOk && peerOk) {
            val ownFixes = ownHistory + Fix(own!!.lat, own.lon, own.accuracyM, now - own.age)
            val peerFixes = peerHistory + Fix(peer!!.lat, peer.lon, peer.accuracyM, peerAt!!)
            val smOwn = smoothFixes(ownFixes, now, maxAgeSec = Radar3.OWN_FIX_MAX_AGE_SEC)
            val smPeer = smoothFixes(peerFixes, now, maxAgeSec = peerMaxAgeSec)
            if (smOwn != null && smPeer != null) {
                val trueDistanceM = Radar3.haversineMeters(smOwn.lat, smOwn.lon, smPeer.lat, smPeer.lon)
                val bearingDeg = Radar3.initialBearingDegrees(smOwn.lat, smOwn.lon, smPeer.lat, smPeer.lon)
                val haloM = sqrt(smOwn.accuracyM * smOwn.accuracyM + smPeer.accuracyM * smPeer.accuracyM)
                // F1: the caller passes the hysteresis output; without it use the instantaneous rule.
                val contradicted = rssiContradicted
                    ?: rssiContradictsGps(trueDistanceM, rssiDbm, rssiAgeSec)
                if (contradicted) {
                    // LOC-FAR + F1: an indoor GPS can be confidently wrong by 100+ m; the BLE signal
                    // bounds the distance. Distance = the RSSI estimate (0 when unknown), never at the
                    // rim; label from the RSSI distance (F3); no bearing (F2).
                    val d = rssiDistanceM?.takeIf { it.isFinite() }?.let { max(0.0, it) }
                    val (kind, label) = rssiLabel(d)
                    return Radar6Plot.Point(
                        bearingDeg = bearingDeg,
                        bearingKnown = false,
                        distanceM = d ?: 0.0,
                        trueDistanceM = trueDistanceM,
                        haloM = haloM,
                        label = label,
                        labelKind = kind,
                        clamped = false,
                        rangeM = rangeM,
                        own = smOwn,
                        peer = smPeer,
                        rssiOverride = true,
                    )
                }
                val (labelKind, label) = r6Label(trueDistanceM, haloM)
                val clamped = rangeM != null && rangeM > 0 && trueDistanceM > rangeM
                // F2: a direction only when it can be known.
                val bearingKnown = trueDistanceM > 2.0 * haloM &&
                    smOwn.accuracyM <= BEARING_MAX_ACCURACY_M && smPeer.accuracyM <= BEARING_MAX_ACCURACY_M &&
                    compassOk(headingAccuracyDeg)
                return Radar6Plot.Point(
                    bearingDeg = bearingDeg,
                    bearingKnown = bearingKnown,
                    distanceM = if (clamped) rangeM!!.toDouble() else trueDistanceM,
                    trueDistanceM = trueDistanceM,
                    haloM = haloM,
                    label = label,
                    labelKind = labelKind,
                    clamped = clamped,
                    rangeM = rangeM,
                    own = smOwn,
                    peer = smPeer,
                )
            }
        }

        return Radar6Plot.ListEntry(
            distanceM = listDistance(rssiDistanceM),
            label = r6ListLabel(rssiDistanceM),
        )
    }

    /**
     * F1 (core `rssiUpperBoundM`): the largest distance (m) physically compatible with this RSSI.
     * [Double.NaN] when the RSSI is not finite, so every comparison against it is false.
     */
    fun rssiUpperBoundM(rssiDbm: Double?): Double {
        if (rssiDbm == null || !rssiDbm.isFinite()) return Double.NaN
        return 10.0.pow((RSSI_BOUND_TX_DBM - rssiDbm + RSSI_BOUND_MARGIN_DB) / (10.0 * RSSI_BOUND_N_MIN))
    }

    /** F1 (instantaneous): a fresh RSSI (0..10 s) whose upper bound is below the GPS distance. */
    fun rssiContradictsGps(gpsDistanceM: Double, rssiDbm: Double?, rssiAgeSec: Double?): Boolean =
        gpsDistanceM.isFinite() &&
            rssiAgeSec != null && rssiAgeSec.isFinite() &&
            rssiAgeSec >= 0.0 && rssiAgeSec <= CLOSE_RSSI_MAX_AGE_SEC &&
            gpsDistanceM > rssiUpperBoundM(rssiDbm)

    /** F1 hysteresis state per friend; RAM only, the caller keeps one per peer. */
    data class RssiContradictionState(
        val active: Boolean = false,
        val streak: Int = 0,
        val lastAt: Long? = null,
    )

    /**
     * F1 hysteresis, one call per radar tick per friend: enter after [CONTRADICT_ENTER_TICKS]
     * consecutive contradicted ticks; stay while the last contradiction is at most
     * [CONTRADICT_EXIT_SEC] old.
     */
    fun rssiContradictionStep(
        state: RssiContradictionState?,
        now: Long,
        contradicted: Boolean,
    ): RssiContradictionState {
        val s = state ?: RssiContradictionState()
        if (contradicted) {
            val streak = s.streak + 1
            return RssiContradictionState(
                active = s.active || streak >= CONTRADICT_ENTER_TICKS,
                streak = streak,
                lastAt = now,
            )
        }
        val active = s.active && s.lastAt != null && now - s.lastAt <= CONTRADICT_EXIT_SEC
        return RssiContradictionState(active = active, streak = 0, lastAt = if (active) s.lastAt else null)
    }

    /** F2: compass usable for a bearing: unknown (null) counts as usable; else 0..45 deg. */
    private fun compassOk(headingAccuracyDeg: Double?): Boolean {
        if (headingAccuracyDeg == null) return true
        return headingAccuracyDeg.isFinite() && headingAccuracyDeg >= 0.0 &&
            headingAccuracyDeg <= COMPASS_MAX_ACCURACY_DEG
    }

    /** LOG-v1 metres bucket; not finite / negative -> `none`. */
    fun meterBucket(m: Double?): String {
        if (m == null || !m.isFinite() || m < 0.0) return "none"
        val i = LOG_METER_BOUNDS.indexOfFirst { m <= it }
        return if (i < 0) LOG_METER_LABELS.last() else LOG_METER_LABELS[i]
    }

    /** LOG-v1 RSSI bucket; null / not finite -> `none`. */
    fun rssiBucket(dbm: Double?): String {
        if (dbm == null || !dbm.isFinite()) return "none"
        val i = LOG_RSSI_BOUNDS.indexOfFirst { dbm > it }
        return if (i < 0) LOG_RSSI_LABELS.last() else LOG_RSSI_LABELS[i]
    }

    /** core `radarPlotLogDetail` (buckets only, never coordinates); [freshRssiDbm] only when <= 10 s old. */
    fun logDetail(plot: Radar6Plot.Point, freshRssiDbm: Double?): Map<String, Any> = linkedMapOf(
        "halo_b" to meterBucket(plot.haloM),
        "gps_dist_b" to meterBucket(plot.trueDistanceM),
        "rssi_b" to rssiBucket(freshRssiDbm),
        "label" to plot.labelKind,
        "rssi_override" to plot.rssiOverride,
        "bearing" to plot.bearingKnown,
    )

    /**
     * r6 label (core `r6Label`): > 2 x halo exact, > halo approx, else "close by" with NO number —
     * F3, the halo is an uncertainty, not a distance, so "close by (~25 m)" must never be printed.
     */
    private fun r6Label(distanceM: Double, haloM: Double): Pair<String, String> = when {
        distanceM > 2.0 * haloM -> "exact" to "${jsRound(distanceM)} m"
        distanceM > haloM -> "approx" to "~${jsRound(distanceM)} m"
        else -> "close" to "close by"
    }

    /** F3: RSSI distance label: unknown or < 5 m -> "close by" (no false "~1 m"), else "~N m". */
    private fun rssiLabel(distanceM: Double?): Pair<String, String> =
        if (distanceM == null || distanceM < RSSI_NUMBER_MIN_M) {
            "close" to "close by"
        } else {
            "approx" to "~${jsRound(distanceM)} m"
        }

    private fun listDistance(rssiDistanceM: Double?): Double? =
        if (rssiDistanceM != null && rssiDistanceM.isFinite()) max(0.0, rssiDistanceM) else null

    /** "Nearby, no direction" row (core `r6ListLabel`): unknown -> plain; < 5 m -> "Close by…" (F3). */
    fun r6ListLabel(rssiDistanceM: Double?): String {
        val d = listDistance(rssiDistanceM) ?: return "Nearby, no direction"
        if (d < RSSI_NUMBER_MIN_M) return "Close by, no direction"
        return "Nearby, no direction (~${jsRound(d)} m)"
    }

    /** JS `Math.round` (ties towards +infinity); every r6 distance/halo is positive. */
    private fun jsRound(x: Double): Long = Math.round(x)
}

/**
 * Result of [Radar6.plotR6] (r6 §1): never a ring. A GPS friend is a [Point] (the halo carries
 * the uncertainty), a friend without a usable GPS fix is a [ListEntry].
 */
sealed class Radar6Plot {
    data class Point(
        val bearingDeg: Double,
        /** F2: the bearing may be drawn; false -> the "direction unknown" presentation. */
        val bearingKnown: Boolean,
        /** Distance used for layout: clamped to [rangeM] at the rim. */
        val distanceM: Double,
        /** Unsolved distance (may exceed [rangeM]); drives the label. */
        val trueDistanceM: Double,
        /** Halo radius u = sqrt(own_acc^2 + peer_acc^2). */
        val haloM: Double,
        val label: String, // "60 m" | "~30 m" | "close by" (F3: never the uncertainty number)
        val labelKind: String, // "exact" | "approx" | "close"
        val clamped: Boolean,
        val rangeM: Int?,
        val own: Radar6.SmoothedFix,
        val peer: Radar6.SmoothedFix,
        /** F1: the RSSI contradicted the GPS; [distanceM] is the RSSI distance (0 when unknown). */
        val rssiOverride: Boolean = false,
    ) : Radar6Plot()

    data class ListEntry(val distanceM: Double?, val label: String) : Radar6Plot()
}
