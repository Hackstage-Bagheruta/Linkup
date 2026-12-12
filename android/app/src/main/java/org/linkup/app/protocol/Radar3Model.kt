package org.linkup.app.protocol

import kotlin.math.abs
import kotlin.math.asin
import kotlin.math.floor
import kotlin.math.max
import org.linkup.app.signal.GeoMath

/**
 * RADAR-3 Android pure model (docs/spec/RADAR-3.md, SPEC v1.3.1 LOC flags).
 * Mirrors core/radar/radar.mjs and the shared radar3_vectors.json exactly; no Android types.
 */
object Radar3 {
    const val FRAME_TYPE = 0x04
    const val HEADER_LEN = 38
    const val PLAINTEXT_LEN = 16
    const val PAYLOAD_LEN = 44
    const val TTL_SEC = 30

    const val MIN_TX_INTERVAL_SEC = 5L
    const val PROXIMITY_TX_INTERVAL_SEC = 30L
    const val PROXIMITY_WINDOW_SEC = 60L
    const val REQ_WINDOW_SEC = 30L
    const val CACHE_TTL_SEC = 45L
    const val OWN_FIX_MAX_AGE_SEC = 10L
    const val STOP_WINDOW_SEC = 45L
    const val NET_FIX_MAX_AGE_SEC = 60L

    const val FLAG_STOP = 0x01
    const val FLAG_REQ = 0x02
    const val FLAG_NOFIX = 0x04
    const val KNOWN_FLAGS_MASK = 0x07

    /** Half away from zero, like Swift `.rounded()` and core/radar `roundHalfAway`. */
    fun roundHalfAway(x: Double): Double = Math.signum(x) * floor(abs(x) + 0.5)

    /** Degrees -> 1e-7 deg quantized to the nearest 100 (one rounding; SPEC v1.3.1). */
    fun quantizeE7(deg: Double): Int {
        require(deg.isFinite()) { "coordinate not finite" }
        val q = roundHalfAway((deg * 1e7) / 100.0) * 100.0
        return if (q == 0.0) 0 else q.toInt()
    }

    /** Metres -> decimetres: 0 when unknown, else clamped 1..65535. */
    fun accuracyDm(meters: Double): Int {
        if (!meters.isFinite() || meters <= 0.0) return 0
        return max(1, minOf(65535, roundHalfAway(meters * 10.0).toInt()))
    }

    data class OwnFix(val age: Long, val accuracyM: Double)

    /** Own fix with its coordinates (the service keeps the raw Location; Radar3 keeps age/accuracy). */
    data class OwnFixWithCoords(val fix: OwnFix, val lat: Double, val lon: Double)

    data class SenderDecision(
        val send: Boolean,
        val reason: String,
        val flags: Int = 0,
        val coords: Boolean = false,
        val intervalSec: Long = 0L,
    )

    /** RADAR-3 §4 sender policy, including the #4230 proximity trigger and RADAR-6 §Find cadence. */
    fun senderDecision(
        now: Long,
        sharingEnabled: Boolean,
        radarOpen: Boolean,
        appForeground: Boolean,
        backgroundLocation: Boolean,
        friendHasKey: Boolean,
        friendSeenAgo: Long?,
        lastTxAt: Long?,
        reqUntil: Long?,
        ownFix: OwnFix?,
        /**
         * RADAR-6 §Find (no wire change): local receive time of this friend's last FLAG_REQ.
         * A REQ <= 3 s old answers on a 2 s floor instead of the 5 s radar-open cadence.
         */
        lastReqAt: Long? = null,
    ): SenderDecision {
        if (!friendHasKey) return SenderDecision(false, "no_key")
        if (friendSeenAgo == null || friendSeenAgo < 0 || friendSeenAgo > PROXIMITY_WINDOW_SEC) {
            return SenderDecision(false, "out_of_range")
        }
        if (!appForeground && !backgroundLocation) return SenderDecision(false, "background")

        val requested = reqUntil != null && now < reqUntil
        // RADAR-6 §Find: the finder repeats FLAG_REQ every 2 s; while its last REQ is <= 3 s old
        // this phone answers on the 2 s floor. The Find REQ path must NOT touch lastTxAt.
        val findActive = lastReqAt != null &&
            now - lastReqAt >= 0 &&
            now - lastReqAt <= Radar6.FIND_REQ_MAX_AGE_SEC
        val fast = radarOpen || requested
        val fixOk = ownFix != null &&
            ownFix.age in 0..OWN_FIX_MAX_AGE_SEC &&
            ownFix.accuracyM.isFinite() &&
            ownFix.accuracyM > 0.0

        val flags: Int
        val coords: Boolean
        if (sharingEnabled && fixOk) {
            flags = if (radarOpen) FLAG_REQ else 0
            coords = true
        } else if (radarOpen) {
            flags = FLAG_REQ or FLAG_NOFIX
            coords = false
        } else {
            return SenderDecision(false, if (sharingEnabled) "no_fix" else "sharing_off")
        }

        val interval = when {
            findActive -> Radar6.FIND_MIN_TX_INTERVAL_SEC
            fast -> MIN_TX_INTERVAL_SEC
            else -> PROXIMITY_TX_INTERVAL_SEC
        }
        if (lastTxAt != null && abs(now - lastTxAt) < interval) {
            return SenderDecision(false, "rate", intervalSec = interval)
        }
        return SenderDecision(true, "ok", flags = flags, coords = coords, intervalSec = interval)
    }

    data class StopFriend(
        val id: String,
        val hasKey: Boolean,
        val seenAgo: Long?,
        val lastCoordsTxAt: Long?,
    )

    /** RADAR-3 §3: on sharing ON -> OFF, friends that must get one FLAG_STOP now. */
    fun stopTargets(now: Long, friends: List<StopFriend>): List<String> = friends.filter { f ->
        f.hasKey &&
            f.seenAgo != null &&
            f.seenAgo <= PROXIMITY_WINDOW_SEC &&
            f.lastCoordsTxAt != null &&
            now - f.lastCoordsTxAt <= STOP_WINDOW_SEC
    }.map { it.id }

    data class RadarFix(val lat: Double, val lon: Double, val accuracyM: Double, val rxAt: Long)

    data class ReceivedEntry(val fix: RadarFix? = null, val reqUntil: Long? = null)

    /** RADAR-3 §5 receiver cache; RAM only, local receive clock. */
    fun applyReceived(entry: ReceivedEntry?, p: V13Crypto.LocPlaintext, now: Long): ReceivedEntry {
        var fix = entry?.fix
        var reqUntil = entry?.reqUntil
        if (p.isStopRevoke) return ReceivedEntry()
        if (p.isRequest) reqUntil = now + REQ_WINDOW_SEC
        if (!p.isNoFix) {
            fix = RadarFix(
                lat = p.latE7 / 1e7,
                lon = p.lonE7 / 1e7,
                accuracyM = p.accuracyDm / 10.0,
                rxAt = now,
            )
        }
        return ReceivedEntry(fix, reqUntil)
    }

    fun cachedFix(entry: ReceivedEntry?, now: Long): RadarFix? {
        val f = entry?.fix ?: return null
        return if (now - f.rxAt <= CACHE_TTL_SEC) f else null
    }

    data class UwbFix(val bearingDeg: Double, val distanceM: Double)

    data class PeerFix(val lat: Double, val lon: Double, val accuracyM: Double, val rxAt: Long)

    data class NetFix(
        val lat: Double,
        val lon: Double,
        val accuracyM: Double,
        val createdAt: Long,
        val rxAt: Long? = null,
    )

    data class Plot(
        val kind: String, // "bearing" | "ring"
        val source: String, // "uwb" | "gps" | "net" | "rssi"
        val absolute: Double? = null,
        val relative: Double? = null,
        val distance: Double,
        val ageSec: Long? = null,
        /** r5 (#4682): "precise" | "approximate" for GPS/NET bearings, null otherwise. */
        val precision: String? = null,
        /** r5: half-angle (deg) of the uncertainty wedge = asin(combined / distance). */
        val uncertaintyDeg: Double? = null,
    )

    /**
     * r5 (#4682): combined = own + peer accuracy.
     * dist > 2 × combined -> "precise"; combined < dist <= 2 × combined -> "approximate";
     * dist <= combined (or invalid input) -> "none" (distance ring, no direction).
     */
    fun gpsPrecision(selfAccM: Double, peerAccM: Double, distM: Double): String {
        if (!selfAccM.isFinite() || !peerAccM.isFinite() || !distM.isFinite()) return "none"
        if (selfAccM <= 0.0 || peerAccM <= 0.0 || distM <= 0.0) return "none"
        val combined = selfAccM + peerAccM
        if (distM <= combined) return "none"
        return if (distM > 2.0 * combined) "precise" else "approximate"
    }

    /** r5: half-angle of the uncertainty wedge; 90 when distance <= combined accuracy. */
    fun uncertaintyDegrees(selfAccM: Double, peerAccM: Double, distM: Double): Double {
        val r = (selfAccM + peerAccM) / distM
        return if (r >= 1.0) 90.0 else Math.toDegrees(asin(r))
    }

    /**
     * RADAR-3 §6 source precedence: UWB > BLE GPS > NET GPS > RSSI ring.
     * A GPS/NET arrow is drawn only when both accuracies are much smaller than the distance.
     */
    fun radarPlot(
        now: Long,
        headingDeg: Double,
        ownFix: OwnFix?,
        ownLat: Double?,
        ownLon: Double?,
        entry: ReceivedEntry?,
        netFix: NetFix?,
        rssiDistanceM: Double?,
        uwb: UwbFix?,
    ): Plot {
        if (uwb != null && uwb.bearingDeg.isFinite() && uwb.distanceM.isFinite() && uwb.distanceM >= 0.0) {
            val rel = normalize(headingDeg, uwb.bearingDeg)
            return Plot("bearing", "uwb", absolute = uwb.bearingDeg, relative = rel, distance = uwb.distanceM)
        }

        val ownOk = ownFix != null &&
            ownFix.age in 0..OWN_FIX_MAX_AGE_SEC &&
            ownFix.accuracyM.isFinite() &&
            ownFix.accuracyM > 0.0 &&
            ownLat != null && ownLon != null
        val ble = if (ownOk) cachedFix(entry, now) else null
        if (ownOk && ble != null && ble.accuracyM.isFinite() && ble.accuracyM > 0.0) {
            return gpsPlot(ownFix!!.accuracyM, ownLat!!, ownLon!!, ble.lat, ble.lon, ble.accuracyM, headingDeg, "gps", null)
        }

        if (ownOk && netFix != null) {
            val netAge = max(0L, now - netFix.createdAt)
            val rxAge = if (netFix.rxAt != null) max(0L, now - netFix.rxAt) else netAge
            if (netAge <= NET_FIX_MAX_AGE_SEC && rxAge <= NET_FIX_MAX_AGE_SEC &&
                netFix.accuracyM.isFinite() && netFix.accuracyM > 0.0
            ) {
                return gpsPlot(ownFix!!.accuracyM, ownLat!!, ownLon!!, netFix.lat, netFix.lon, netFix.accuracyM, headingDeg, "net", netAge)
            }
        }

        return Plot("ring", "rssi", distance = rssiDistanceM ?: 0.0)
    }

    /** r5 (#4682): GPS/NET bearing with `precision` + uncertainty wedge, or a ring when unsure. */
    private fun gpsPlot(
        selfAccM: Double,
        ownLat: Double,
        ownLon: Double,
        peerLat: Double,
        peerLon: Double,
        peerAccM: Double,
        headingDeg: Double,
        source: String,
        ageSec: Long?,
    ): Plot {
        val dist = haversineMeters(ownLat, ownLon, peerLat, peerLon)
        if (gpsPrecision(selfAccM, peerAccM, dist) == "none") {
            return Plot("ring", source, distance = if (dist.isFinite()) max(0.0, dist) else 0.0, ageSec = ageSec)
        }
        val bearing = initialBearingDegrees(ownLat, ownLon, peerLat, peerLon)
        return Plot(
            "bearing",
            source,
            absolute = bearing,
            relative = normalize(headingDeg, bearing),
            distance = dist,
            ageSec = ageSec,
            precision = gpsPrecision(selfAccM, peerAccM, dist),
            uncertaintyDeg = uncertaintyDegrees(selfAccM, peerAccM, dist),
        )
    }

    private fun normalize(headingDeg: Double, bearingDeg: Double): Double {
        val r = (bearingDeg - headingDeg) % 360.0
        return if (r < 0) r + 360.0 else r
    }

    /** RADAR-3 §6 freezes `R = 6371000`; the shared helper takes it as an argument (AUDIT-7). */
    private const val R = GeoMath.RADAR_EARTH_RADIUS_M

    fun haversineMeters(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double =
        GeoMath.distanceMeters(lat1, lon1, lat2, lon2, R)

    fun initialBearingDegrees(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double =
        GeoMath.initialBearingDeg(lat1, lon1, lat2, lon2)
}
