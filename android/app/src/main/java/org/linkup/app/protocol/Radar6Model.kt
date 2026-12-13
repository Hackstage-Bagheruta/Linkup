package org.linkup.app.protocol

import kotlin.math.max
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
     * LOC-FAR (6db53ab1, LOC-FUSE §8): a fresh Kalman RSSI strictly above this (dBm) means the friend is
     * next to you, whatever an indoor GPS says.
     */
    const val CLOSE_RSSI_DBM = -65.0

    /** The RSSI must be at most this old (s) to override GPS. */
    const val CLOSE_RSSI_MAX_AGE_SEC = 10.0

    /** Only a GPS distance beyond this (m) is overridden; a near GPS point keeps its distance. */
    const val CLOSE_RSSI_MIN_GPS_M = 10.0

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
                if (strongRssiOverridesGps(trueDistanceM, rssiDbm, rssiAgeSec)) {
                    // LOC-FAR: an indoor GPS can be confidently wrong by 100+ m; a strong fresh BLE signal
                    // cannot. "close by", at the RSSI distance (0 when unknown), never on the rim.
                    val d = rssiDistanceM?.takeIf { it.isFinite() }?.let { max(0.0, it) }
                    return Radar6Plot.Point(
                        bearingDeg = bearingDeg,
                        distanceM = d ?: 0.0,
                        trueDistanceM = trueDistanceM,
                        haloM = haloM,
                        label = if (d == null) "close by" else "close by (~${jsRound(d)} m)",
                        labelKind = "close",
                        clamped = false,
                        rangeM = rangeM,
                        own = smOwn,
                        peer = smPeer,
                        rssiOverride = true,
                    )
                }
                val labelKind = labelKind(trueDistanceM, haloM)
                val clamped = rangeM != null && rangeM > 0 && trueDistanceM > rangeM
                return Radar6Plot.Point(
                    bearingDeg = bearingDeg,
                    distanceM = if (clamped) rangeM!!.toDouble() else trueDistanceM,
                    trueDistanceM = trueDistanceM,
                    haloM = haloM,
                    label = labelFor(labelKind, trueDistanceM, haloM),
                    labelKind = labelKind,
                    clamped = clamped,
                    rangeM = rangeM,
                    own = smOwn,
                    peer = smPeer,
                )
            }
        }

        val distanceM = if (rssiDistanceM != null && rssiDistanceM.isFinite()) {
            max(0.0, rssiDistanceM)
        } else {
            null
        }
        val label = if (distanceM == null) {
            "Nearby, no direction"
        } else {
            "Nearby, no direction (~${jsRound(distanceM)} m)"
        }
        return Radar6Plot.ListEntry(distanceM = distanceM, label = label)
    }

    /** LOC-FAR (core `strongRssiOverridesGps`): RSSI > -65 dBm (strict), 0 <= age <= 10 s, GPS distance > 10 m. */
    fun strongRssiOverridesGps(gpsDistanceM: Double, rssiDbm: Double?, rssiAgeSec: Double?): Boolean =
        gpsDistanceM.isFinite() && gpsDistanceM > CLOSE_RSSI_MIN_GPS_M &&
            rssiDbm != null && rssiDbm.isFinite() && rssiDbm > CLOSE_RSSI_DBM &&
            rssiAgeSec != null && rssiAgeSec.isFinite() && rssiAgeSec >= 0.0 && rssiAgeSec <= CLOSE_RSSI_MAX_AGE_SEC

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
    )

    /** Label bucket from the same thresholds as core/radar: > 2 x halo exact, > halo approx, else close. */
    private fun labelKind(distanceM: Double, haloM: Double): String = when {
        distanceM > 2.0 * haloM -> "exact"
        distanceM > haloM -> "approx"
        else -> "close"
    }

    private fun labelFor(kind: String, distanceM: Double, haloM: Double): String = when (kind) {
        "exact" -> "${jsRound(distanceM)} m"
        "approx" -> "~${jsRound(distanceM)} m"
        else -> "close by (~${jsRound(haloM)} m)"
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
        /** Distance used for layout: clamped to [rangeM] at the rim. */
        val distanceM: Double,
        /** Unsolved distance (may exceed [rangeM]); drives the label. */
        val trueDistanceM: Double,
        /** Halo radius u = sqrt(own_acc^2 + peer_acc^2). */
        val haloM: Double,
        val label: String, // "60 m" | "~30 m" | "close by (~14 m)"
        val labelKind: String, // "exact" | "approx" | "close"
        val clamped: Boolean,
        val rangeM: Int?,
        val own: Radar6.SmoothedFix,
        val peer: Radar6.SmoothedFix,
        /** LOC-FAR: a strong fresh BLE RSSI replaced a far GPS distance ([distanceM] = RSSI distance). */
        val rssiOverride: Boolean = false,
    ) : Radar6Plot()

    data class ListEntry(val distanceM: Double?, val label: String) : Radar6Plot()
}
