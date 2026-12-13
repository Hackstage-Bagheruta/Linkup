package org.linkup.app.signal

import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * AUDIT-7 (1a72fe0d): the one great-circle helper.
 *
 * Before this file, haversine existed four times (`Radar3Model.haversineMeters`, `V13Crypto
 * .haversineDistanceMeters`, `VenueSelector.haversineMeters`, `ReportProtocol.distanceM`) and the initial
 * bearing twice (`Radar3Model.initialBearingDegrees`, `V13Crypto.initialBearingDeg`), with two different Earth
 * radii. Every call site delegates here now.
 *
 * Pure math only (no Android types), so protocol, map and radar code can share it.
 *
 * Two radii are intentional and must not be unified:
 * - [EARTH_RADIUS_M] = 6 371 008.8 m (IUGG mean radius) for venue selection and report proximity;
 * - [RADAR_EARTH_RADIUS_M] = 6 371 000 m, frozen by `docs/spec/RADAR-3.md` §6 and replayed by
 *   `core/radar/traces/radar3_vectors.json`, so radar/LOC distances stay bit-identical to the reference model.
 */
object GeoMath {
    /** Mean Earth radius in metres (IUGG mean radius), used by venue selection and report proximity. */
    const val EARTH_RADIUS_M: Double = 6_371_008.8

    /** Earth radius frozen by RADAR-3 §6 (`R = 6371000`); the radar vectors depend on this exact value. */
    const val RADAR_EARTH_RADIUS_M: Double = 6_371_000.0

    /**
     * Great-circle distance in metres between two WGS-84 points.
     *
     * Uses the haversine with `atan2(sqrt(a), sqrt(1 - a))` (numerically stable near antipodes) and clamps `a`
     * into 0..1 so rounding can never produce a NaN.
     */
    fun distanceMeters(
        lat1: Double,
        lon1: Double,
        lat2: Double,
        lon2: Double,
        radiusM: Double = EARTH_RADIUS_M,
    ): Double {
        val dLat = Math.toRadians(lat2 - lat1)
        val dLon = Math.toRadians(lon2 - lon1)
        val sinLat = sin(dLat / 2.0)
        val sinLon = sin(dLon / 2.0)
        val a = (
            sinLat * sinLat +
                cos(Math.toRadians(lat1)) * cos(Math.toRadians(lat2)) * sinLon * sinLon
            ).coerceIn(0.0, 1.0)
        return 2.0 * radiusM * atan2(sqrt(a), sqrt(1.0 - a))
    }

    /** Initial great-circle bearing in degrees, normalised to 0..360. */
    fun initialBearingDeg(lat1: Double, lon1: Double, lat2: Double, lon2: Double): Double {
        val phi1 = Math.toRadians(lat1)
        val phi2 = Math.toRadians(lat2)
        val dLambda = Math.toRadians(lon2 - lon1)
        val y = sin(dLambda) * cos(phi2)
        val x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        return normalizeDeg(Math.toDegrees(atan2(y, x)))
    }

    /** Bearing relative to the phone's compass heading: the arrow/find angle, normalised to 0..360. */
    fun relativeBearingDeg(bearingDeg: Double, headingDeg: Double): Double = normalizeDeg(bearingDeg - headingDeg)

    /** Normalises any angle in degrees to 0..360 (no finiteness guard; callers with sensors use CompassMath). */
    fun normalizeDeg(deg: Double): Double {
        val r = deg % 360.0
        return if (r < 0.0) r + 360.0 else r
    }
}
