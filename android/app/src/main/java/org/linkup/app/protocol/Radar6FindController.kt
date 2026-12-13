package org.linkup.app.protocol

/**
 * RADAR-6 §Find pure state machine (no Android imports, no service/UI calls).
 *
 * The caller (LinkUpBleService, Phase 2) owns the radios and counters and simply feeds ticks:
 * `enter(peerId, now)` when Find starts, `tick(now, distanceM, haloM, rssiDbm, labelKind)` on every
 * radar/GPS update, `exit()` when it ends. The returned [FindActions] says what to do next:
 * request a fresh LOC (2 s cadence), switch GPS to high accuracy, show warmer/colder, vibrate.
 *
 * It is deliberately stateless about time beyond the last request/tick: no clocks, no threads.
 */
class Radar6FindController {
    enum class WarmerColder { NONE, WARMER, COLDER, ARRIVED }

    data class FindActions(
        /** Send FLAG_REQ to [activePeer] now (first tick of a session, then every 2 s). */
        val requestLoc: Boolean = false,
        /** Keep GPS at high accuracy while Find is active. */
        val gpsHighAccuracy: Boolean = false,
        val warmerColder: WarmerColder = WarmerColder.NONE,
        /** Arrival transition, or every [VIBRATE_STEP_M] metres of net approach. */
        val shouldVibrate: Boolean = false,
        /** Total Find sessions started since this controller was created. */
        val sessionCount: Int = 0,
    )

    private var peerId: String? = null
    private var lastReqAtSec: Long? = null
    private var previousDistanceM: Double? = null
    private var previousRssiDbm: Int? = null
    private var vibrateBaselineM: Double? = null
    private var arrived: Boolean = false

    /** Number of [enter] calls; the service reports it as the `find_sessions` relay counter. */
    var sessionCount: Int = 0
        private set

    val isActive: Boolean
        get() = peerId != null

    val activePeer: String?
        get() = peerId

    /** Starts (or restarts) a Find session for [peerId]; the next tick requests a LOC immediately. */
    fun enter(peerId: String, nowSec: Long) {
        this.peerId = peerId
        // A request made just before `nowSec` still counts, so the first tick fires without
        // needing to remember whether it happened yet.
        lastReqAtSec = nowSec - REQ_INTERVAL_SEC
        previousDistanceM = null
        previousRssiDbm = null
        vibrateBaselineM = null
        arrived = false
        sessionCount += 1
    }

    /** Ends the session: no more LOC requests and no high-accuracy GPS. [sessionCount] is kept. */
    fun exit() {
        peerId = null
        lastReqAtSec = null
        previousDistanceM = null
        previousRssiDbm = null
        vibrateBaselineM = null
        arrived = false
    }

    /**
     * One update. [distanceM] is the r6 point distance (or the no-direction list distance);
     * [haloM] is its uncertainty halo. Without a distance, [rssiDbm] gives the trend (closer =
     * less negative); `labelKind == "close"` is a last-resort "getting warmer" hint.
     */
    fun tick(
        nowSec: Long,
        distanceM: Double?,
        haloM: Double? = null,
        rssiDbm: Int? = null,
        labelKind: String? = null,
    ): FindActions {
        if (peerId == null) return FindActions(sessionCount = sessionCount)

        val lastReq = lastReqAtSec
        val request = lastReq == null || nowSec - lastReq >= REQ_INTERVAL_SEC
        if (request) lastReqAtSec = nowSec

        val distance = distanceM?.takeIf { it.isFinite() && it >= 0.0 }
        val halo = haloM?.takeIf { it.isFinite() && it > 0.0 }
        var warmerColder = WarmerColder.NONE
        var vibrate = false

        if (distance != null) {
            val arrivedNow = distance <= ARRIVE_DISTANCE_M || (halo != null && distance <= halo)
            if (arrivedNow) {
                warmerColder = WarmerColder.ARRIVED
                if (!arrived) vibrate = true
                arrived = true
                vibrateBaselineM = null
            } else {
                arrived = false
                val previous = previousDistanceM
                if (previous != null) {
                    val approach = previous - distance // positive = closer
                    warmerColder = when {
                        approach > TREND_EPSILON_M -> WarmerColder.WARMER
                        approach < -TREND_EPSILON_M -> WarmerColder.COLDER
                        else -> WarmerColder.NONE
                    }
                }
                vibrate = updateVibration(distance)
            }
            previousDistanceM = distance
        } else if (rssiDbm != null) {
            val previous = previousRssiDbm
            if (previous != null) {
                warmerColder = when {
                    rssiDbm > previous + RSSI_TREND_EPSILON_DBM -> WarmerColder.WARMER
                    rssiDbm < previous - RSSI_TREND_EPSILON_DBM -> WarmerColder.COLDER
                    else -> WarmerColder.NONE
                }
            }
            previousRssiDbm = rssiDbm
        } else if (labelKind == "close") {
            // No numbers at all, but the r6 label says the friend is close by.
            warmerColder = WarmerColder.WARMER
        }

        return FindActions(
            requestLoc = request,
            gpsHighAccuracy = true,
            warmerColder = warmerColder,
            shouldVibrate = vibrate,
            sessionCount = sessionCount,
        )
    }

    /** True once per [VIBRATE_STEP_M] of net approach; rebases when the friend moves away. */
    private fun updateVibration(distanceM: Double): Boolean {
        val baseline = vibrateBaselineM
        if (baseline == null) {
            vibrateBaselineM = distanceM
            return false
        }
        if (distanceM <= baseline - VIBRATE_STEP_M) {
            vibrateBaselineM = distanceM
            return true
        }
        if (distanceM > baseline) {
            // Moving away: count the next 2 m from the new furthest point.
            vibrateBaselineM = distanceM
        }
        return false
    }

    companion object {
        /** Find mode (§Find, no wire change): one FLAG_REQ every 2 s while active. */
        const val REQ_INTERVAL_SEC = 2L

        /** Arrived when the point distance is this close. */
        const val ARRIVE_DISTANCE_M = 10.0

        /** Vibration step: once per 2 m of net approach. */
        const val VIBRATE_STEP_M = 2.0

        /** Below this the distance trend is treated as noise ("steady"). */
        private const val TREND_EPSILON_M = 0.5

        /** RSSI trend dead-band (dBm) for the no-distance fallback. */
        private const val RSSI_TREND_EPSILON_DBM = 2
    }
}
