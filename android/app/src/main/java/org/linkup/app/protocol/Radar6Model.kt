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
     * FIELD-LOC-FAR: an RSSI stronger than this (dBm) proves the phones are next to each other, so it
     * overrides a far GPS distance computed from poor indoor accuracy. -65 dBm ~ 1-2 m on a phone radio.
     */
    const val STRONG_RSSI_DBM = -65.0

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
     * [rssiDbm] is the peer's smoothed RSSI: stronger than [STRONG_RSSI_DBM] it overrides a far GPS
     * distance (FIELD-LOC-FAR) and the label becomes "close by" on [rssiDistanceM].
     */
    fun plotR6(
        now: Long,
        own: OwnFix?,
        peer: PeerFix?,
        ownHistory: List<Fix> = emptyList(),
        peerHistory: List<Fix> = emptyList(),
        rssiDistanceM: Double? = null,
        rssiDbm: Double? = null,
        rangeM: Int? = null,
        peerMaxAgeSec: Long = PEER_FIX_TTL_SEC,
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
                val gpsKind = labelKind(trueDistanceM, haloM)
                // FIELD-LOC-FAR: indoors both fixes can carry 50-100 m of accuracy and still claim a
                // 100 m+ distance for a friend standing next to me. A strong RSSI is direct evidence of
                // proximity, so it wins over that distance and the label becomes "close by".
                val rssiOverride = rssiDbm != null && rssiDbm.isFinite() &&
                    rssiDbm > STRONG_RSSI_DBM && gpsKind != "close"
                val nearM = if (rssiDistanceM != null && rssiDistanceM.isFinite()) {
                    max(0.0, rssiDistanceM)
                } else {
                    haloM
                }
                val clamped = rangeM != null && rangeM > 0 && trueDistanceM > rangeM
                return Radar6Plot.Point(
                    bearingDeg = bearingDeg,
                    distanceM = if (clamped) rangeM!!.toDouble() else trueDistanceM,
                    trueDistanceM = trueDistanceM,
                    haloM = haloM,
                    label = if (rssiOverride) closeByLabel(nearM) else labelFor(gpsKind, trueDistanceM, haloM),
                    labelKind = if (rssiOverride) "close" else gpsKind,
                    clamped = clamped,
                    rangeM = rangeM,
                    own = smOwn,
                    peer = smPeer,
                    gpsLabel = labelFor(gpsKind, trueDistanceM, haloM),
                    gpsLabelKind = gpsKind,
                    rssiOverride = rssiOverride,
                    rssiDbm = if (rssiDbm != null && rssiDbm.isFinite()) rssiDbm else null,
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

    /** Label bucket from the same thresholds as core/radar: > 2 x halo exact, > halo approx, else close. */
    private fun labelKind(distanceM: Double, haloM: Double): String = when {
        distanceM > 2.0 * haloM -> "exact"
        distanceM > haloM -> "approx"
        else -> "close"
    }

    private fun labelFor(kind: String, distanceM: Double, haloM: Double): String = when (kind) {
        "exact" -> "${jsRound(distanceM)} m"
        "approx" -> "~${jsRound(distanceM)} m"
        else -> closeByLabel(haloM)
    }

    private fun closeByLabel(nearM: Double): String = "close by (~${jsRound(nearM)} m)"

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
        /** Label the raw GPS distance would give (FIELD-LOC-FAR keeps it for diagnostics). */
        val gpsLabel: String = label,
        val gpsLabelKind: String = labelKind,
        /** True when a strong RSSI overrode a far GPS distance: [label] is then "close by (~rssi m)". */
        val rssiOverride: Boolean = false,
        /** Peer RSSI (dBm) that drove [rssiOverride], null when unknown. */
        val rssiDbm: Double? = null,
    ) : Radar6Plot()

    data class ListEntry(val distanceM: Double?, val label: String) : Radar6Plot()
}
