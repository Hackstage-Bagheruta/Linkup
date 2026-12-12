package org.linkup.app.signal

import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * CAL-3 (20b681fb) per docs/research/crowd-calibration.md §4.3, §6, §9 items 5–8:
 * - Close-ring crowd levels (devices >= -70 dBm after platform offset)
 * - 2-window (15 s epoch) hysteresis
 * - Fusion with fresh (< 15 min) organizer stage level
 * - Offline stage polygon geofence (bundled nibiru.geojson, even-odd ray casting w/ holes)
 * - Fixed infrastructure beacon filter (iBeacon 0x004C 02 15, Eddystone 0xFEAA)
 * - Locked per-device advert batcher drained on the 2 s crowd tick
 *
 * Exact parity with `ios/LinkUp/Signal/CrowdLevels.swift`.
 */
data class CrowdLevelConstants(
    /** "Close ring": devices at or above this RSSI after platform offset (~4–5 m in a crowd). */
    val closeRingRssiDbm: Int = -70,
    /** UNCALIBRATED: Android receive offset added to raw RSSI before close-ring test; 0 until CAL-4. */
    val androidRssiOffsetDb: Int = 0,
    /** UNCALIBRATED: close-ring device counts (2-min window) for Easy / Busy / Crowded / Packed (§6.2). */
    val levelThresholds: List<Int> = listOf(24, 60, 90, 120),
    /** A new local level must hold for this many 15 s windows before shown (§6.2). */
    val hysteresisWindows: Int = 2,
    /** Organizer level wins while younger than this (§6.3). */
    val organizerFreshSec: Long = 15L * 60L,
    /** Location fix older than this no longer places the phone at a stage. */
    val maxLocationAgeSec: Long = 120L,
) {
    companion object {
        val CAL3 = CrowdLevelConstants()
    }
}

object CrowdLevelModel {
    /** Close-ring device count -> level 0 Quiet .. 4 Packed. */
    fun level(closeRingCount: Int, constants: CrowdLevelConstants = CrowdLevelConstants.CAL3): Int =
        constants.levelThresholds.count { closeRingCount >= it }

    /** True when the advert counts toward the close ring (skips 127 = RSSI unavailable). */
    fun isInCloseRing(rssi: Int, constants: CrowdLevelConstants = CrowdLevelConstants.CAL3): Boolean {
        if (rssi == 127) return false
        return (rssi + constants.androidRssiOffsetDb) >= constants.closeRingRssiDbm
    }
}

/**
 * Shows a new level only after it held for `hysteresisWindows` consecutive adjacent 15 s windows (§6.2).
 * Same epoch counts once; a gap or candidate change restarts the streak; `null` clears immediately.
 */
class CrowdLevelHysteresis(
    constants: CrowdLevelConstants = CrowdLevelConstants.CAL3,
) {
    private val required: Int = maxOf(1, constants.hysteresisWindows)
    var shown: Int? = null
        private set
    private var candidate: Int? = null
    private var candidateStreak: Int = 0
    private var lastCandidateEpoch: Long? = null

    fun update(rawLevel: Int?, epoch: Long): Int? {
        if (rawLevel == null) {
            reset()
            return null
        }
        if (shown == null || rawLevel == shown) {
            shown = rawLevel
            clearCandidate()
            return shown
        }
        if (candidate != rawLevel) {
            candidate = rawLevel
            candidateStreak = 1
            lastCandidateEpoch = epoch
        } else {
            val prev = lastCandidateEpoch
            if (prev == null || epoch == prev + 1L) {
                candidateStreak += 1
                lastCandidateEpoch = epoch
            } else if (epoch > prev + 1L) {
                // Gap in windows: restart consecutive streak at this epoch.
                candidateStreak = 1
                lastCandidateEpoch = epoch
            }
            // Same epoch (epoch == prev) or older: no-op.
        }
        if (candidateStreak >= required) {
            shown = rawLevel
            clearCandidate()
        }
        return shown
    }

    private fun clearCandidate() {
        candidate = null
        candidateStreak = 0
        lastCandidateEpoch = null
    }

    fun reset() {
        shown = null
        clearCandidate()
    }
}

/**
 * Crowd level shown for where the phone is: organizer's while fresh (< 15 min), else local close ring (§6.3).
 */
data class FusedCrowdLevel(
    val level: Int,
    val source: Source,
) {
    enum class Source {
        ORGANIZER,
        LOCAL,
    }

    companion object {
        fun fuse(
            organizerLevel: Int?,
            organizerUpdatedAtSec: Long?,
            localLevel: Int?,
            nowSec: Long,
            constants: CrowdLevelConstants = CrowdLevelConstants.CAL3,
        ): FusedCrowdLevel? {
            if (organizerLevel != null && organizerUpdatedAtSec != null && organizerUpdatedAtSec > 0L) {
                val ageSec = nowSec - organizerUpdatedAtSec
                if (ageSec in 0 until constants.organizerFreshSec) {
                    return FusedCrowdLevel(organizerLevel.coerceIn(0, 4), Source.ORGANIZER)
                }
            }
            if (localLevel == null) return null
            return FusedCrowdLevel(localLevel.coerceIn(0, 4), Source.LOCAL)
        }
    }
}

/**
 * Drops fixed infrastructure beacons (iBeacon / Eddystone) before passive crowd counting (§9 item 7).
 */
object AdvertClassifier {
    const val APPLE_COMPANY_ID: Int = 0x004C
    val EDDYSTONE_UUID: UUID = UUID.fromString("0000FEAA-0000-1000-8000-00805F9B34FB")

    /**
     * Android `ScanRecord.getManufacturerSpecificData(0x004C)` strips the 2-byte company ID,
     * so an iBeacon starts with type `0x02`, length `0x15`.
     */
    fun isIBeaconApplePayload(applePayload: ByteArray?): Boolean {
        if (applePayload == null || applePayload.size < 2) return false
        return applePayload[0] == 0x02.toByte() && applePayload[1] == 0x15.toByte()
    }

    /** Full manufacturer-data bytes including little-endian Apple company ID (`4C 00 02 15`). */
    fun isIBeaconRaw(rawManufacturerData: ByteArray?): Boolean {
        if (rawManufacturerData == null || rawManufacturerData.size < 4) return false
        return rawManufacturerData[0] == 0x4C.toByte() &&
            rawManufacturerData[1] == 0x00.toByte() &&
            rawManufacturerData[2] == 0x02.toByte() &&
            rawManufacturerData[3] == 0x15.toByte()
    }

    fun isEddystone(serviceUuids: Collection<UUID>, serviceDataUuids: Collection<UUID>): Boolean =
        serviceUuids.contains(EDDYSTONE_UUID) || serviceDataUuids.contains(EDDYSTONE_UUID)

    fun isInfrastructureBeacon(
        appleManufacturerPayload: ByteArray?,
        serviceUuids: Collection<UUID>,
        serviceDataUuids: Collection<UUID>,
    ): Boolean = isIBeaconApplePayload(appleManufacturerPayload) ||
        isEddystone(serviceUuids, serviceDataUuids)
}

/**
 * Offline stage attribution: a phone counts toward a stage only when its fresh location fix
 * lies inside that stage's GeoJSON polygon (§6.3). Without a fix -> `null` ("near you").
 */
class StageGeofence private constructor(
    private val fences: List<Fence>,
) {
    data class Fence(
        val stageName: String,
        /** Outer ring followed by optional hole rings, each as list of [lon, lat]. */
        val rings: List<List<DoubleArray>>,
    )

    val stageCount: Int get() = fences.size

    /** Stage name whose polygon contains `(lat, lon)`, or `null`. */
    fun stageName(lat: Double, lon: Double): String? {
        for (fence in fences) {
            if (contains(fence.rings, lon, lat)) {
                return fence.stageName
            }
        }
        return null
    }

    companion object {
        fun fromGeoJson(geoJson: String): StageGeofence {
            val root = JSONObject(geoJson)
            val features = root.optJSONArray("features") ?: return StageGeofence(emptyList())
            val out = ArrayList<Fence>()
            for (i in 0 until features.length()) {
                val feat = features.optJSONObject(i) ?: continue
                val props = feat.optJSONObject("properties") ?: continue
                if (props.optString("kind") != "stage") continue
                val name = props.optString("stage", "").ifBlank { props.optString("name", "") }
                if (name.isBlank()) continue
                val geom = feat.optJSONObject("geometry") ?: continue
                if (geom.optString("type") != "Polygon") continue
                val coords = geom.optJSONArray("coordinates") ?: continue
                val rings = parseRings(coords)
                if (rings.isNotEmpty()) {
                    out.add(Fence(name, rings))
                }
            }
            return StageGeofence(out)
        }

        private fun parseRings(ringsArr: JSONArray): List<List<DoubleArray>> {
            val rings = ArrayList<List<DoubleArray>>(ringsArr.length())
            for (r in 0 until ringsArr.length()) {
                val ringArr = ringsArr.optJSONArray(r) ?: continue
                val pts = ArrayList<DoubleArray>(ringArr.length())
                for (p in 0 until ringArr.length()) {
                    val coord = ringArr.optJSONArray(p) ?: continue
                    if (coord.length() >= 2) {
                        pts.add(doubleArrayOf(coord.optDouble(0), coord.optDouble(1)))
                    }
                }
                if (pts.size >= 3) rings.add(pts)
            }
            return rings
        }

        fun contains(rings: List<List<DoubleArray>>, lon: Double, lat: Double): Boolean {
            if (rings.isEmpty()) return false
            if (!ringContains(rings[0], lon, lat)) return false
            for (i in 1 until rings.size) {
                if (ringContains(rings[i], lon, lat)) return false
            }
            return true
        }

        /** Even-odd ray casting on `[lon, lat]` vertices. */
        fun ringContains(ring: List<DoubleArray>, lon: Double, lat: Double): Boolean {
            if (ring.size < 3) return false
            var inside = false
            var j = ring.size - 1
            for (i in ring.indices) {
                val xi = ring[i][0]
                val yi = ring[i][1]
                val xj = ring[j][0]
                val yj = ring[j][1]
                if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
                    inside = !inside
                }
                j = i
            }
            return inside
        }
    }
}

/**
 * Collects passive BLE adverts off the UI thread; drained once every 2 s crowd tick.
 * Keeps each device once per batch with its strongest valid RSSI (and latest timestamp).
 */
class PassiveAdvertBatcher {
    data class Advert(
        val deviceId: String,
        val rssi: Int,
        val seenAtSec: Long,
    )

    companion object {
        const val MAX_DEVICES_PER_BATCH: Int = 20_000
    }

    private val pending = HashMap<String, Advert>()

    @Synchronized
    fun record(deviceId: String, rssi: Int, seenAtSec: Long) {
        val existing = pending[deviceId]
        if (existing != null) {
            if (rssi != 127 && (existing.rssi == 127 || rssi > existing.rssi)) {
                pending[deviceId] = Advert(deviceId, rssi, maxOf(seenAtSec, existing.seenAtSec))
            } else if (seenAtSec > existing.seenAtSec) {
                pending[deviceId] = Advert(deviceId, existing.rssi, seenAtSec)
            }
        } else if (pending.size < MAX_DEVICES_PER_BATCH) {
            pending[deviceId] = Advert(deviceId, rssi, seenAtSec)
        }
    }

    @Synchronized
    fun drain(): List<Advert> {
        if (pending.isEmpty()) return emptyList()
        val out = ArrayList(pending.values)
        pending.clear()
        return out
    }

    @Synchronized
    fun clear() {
        pending.clear()
    }
}
