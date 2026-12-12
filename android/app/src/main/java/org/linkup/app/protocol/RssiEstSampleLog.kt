package org.linkup.app.protocol

/**
 * Ring buffers for the two LOC-RSSI-EST (method C) inputs and nothing else.
 *
 * Method C is computed on the finder's phone from:
 * - the finder's own GPS track ([addOwnTrack]) — never leaves the phone;
 * - per-friend BLE RSSI samples ([addRssi]) — never leave the phone;
 * - the compass heading paired with RSSI while a body-turn is running ([addTurn]).
 *
 * The log is RAM only and bounded; it is deliberately **not** a location store: no peer id is
 * persisted, nothing is written to disk or to LOG-v1, and every caller can [clear] it. Pure Kotlin
 * (no Android types) so the pruning/dedup rules are unit-tested.
 */
class RssiEstSampleLog(
    private val maxRssiSamplesPerPeer: Int = 64,
    private val maxSampleAgeSec: Double = 120.0,
    private val maxTrackPoints: Int = 120,
    private val maxTrackAgeSec: Double = 120.0,
    private val maxTurnSamples: Int = 64,
    private val maxTurnAgeSec: Double = 45.0,
) {
    private class StampedRssi(val atSec: Double, val rssiDbm: Double, val seenAtMs: Long)
    private class StampedTurn(val atSec: Double, val headingDeg: Double, val rssiDbm: Double)

    private val rssiByPeer = HashMap<String, ArrayDeque<StampedRssi>>()
    private val turnByPeer = HashMap<String, ArrayDeque<StampedTurn>>()
    private val track = ArrayDeque<RssiEst.OwnTrackPoint>()

    /** Last advert timestamp recorded per peer, so a 1 s poll cannot count the same advert twice. */
    private val lastSeenMsByPeer = HashMap<String, Long>()

    /**
     * Records one RSSI reading for [peerIdHex]. Returns false (and records nothing) when the sample
     * is not finite, or when [seenAtMs] repeats the previous advert — a repeated value is not new
     * evidence and would otherwise inflate the posterior's confidence.
     */
    fun addRssi(peerIdHex: String, rssiDbm: Double, atSec: Double, seenAtMs: Long = 0L): Boolean {
        if (!rssiDbm.isFinite() || !atSec.isFinite()) return false
        val lastSeen = lastSeenMsByPeer[peerIdHex]
        if (lastSeen != null && seenAtMs != 0L && seenAtMs <= lastSeen) return false
        if (seenAtMs != 0L) lastSeenMsByPeer[peerIdHex] = seenAtMs
        val deque = rssiByPeer.getOrPut(peerIdHex) { ArrayDeque(maxRssiSamplesPerPeer) }
        if (deque.size >= maxRssiSamplesPerPeer) deque.removeFirst()
        deque.addLast(StampedRssi(atSec, rssiDbm, seenAtMs))
        return true
    }

    /** Records the finder's own GPS fix (RAM only); non-finite or out-of-range fixes are ignored. */
    fun addOwnTrack(lat: Double, lon: Double, accuracyM: Double?, atSec: Double): Boolean {
        if (!lat.isFinite() || !lon.isFinite() || !atSec.isFinite()) return false
        if (lat < -90.0 || lat > 90.0 || lon < -180.0 || lon > 180.0) return false
        val acc = accuracyM?.takeIf { it.isFinite() && it > 0.0 }
        if (track.size >= maxTrackPoints) track.removeFirst()
        track.addLast(RssiEst.OwnTrackPoint(atSec = atSec, lat = lat, lon = lon, accM = acc))
        return true
    }

    /** Rows for the walk-aperture estimator, oldest first, pruned to [maxSampleAgeSec] before [nowSec]. */
    fun walkSamples(peerIdHex: String, nowSec: Double): List<RssiEst.RssiSample> {
        val deque = rssiByPeer[peerIdHex] ?: return emptyList()
        deque.removeAll { nowSec - it.atSec > maxSampleAgeSec }
        return deque.map { RssiEst.RssiSample(atSec = it.atSec, rssiDbm = it.rssiDbm) }
    }

    /** Own track for the walk-aperture estimator, oldest first, pruned to [maxTrackAgeSec]. */
    fun ownTrack(nowSec: Double): List<RssiEst.OwnTrackPoint> {
        track.removeAll { nowSec - it.atSec > maxTrackAgeSec }
        return track.toList()
    }

    /** Records one (heading, RSSI) pair for the body-turn estimate of [peerIdHex]. */
    fun addTurn(peerIdHex: String, headingDeg: Double, rssiDbm: Double, atSec: Double): Boolean {
        if (!headingDeg.isFinite() || !rssiDbm.isFinite() || !atSec.isFinite()) return false
        val deque = turnByPeer.getOrPut(peerIdHex) { ArrayDeque(maxTurnSamples) }
        if (deque.size >= maxTurnSamples) deque.removeFirst()
        deque.addLast(StampedTurn(atSec, headingDeg, rssiDbm))
        return true
    }

    /** Body-turn samples for [peerIdHex] within [maxTurnAgeSec] of [nowSec]. */
    fun turnSamples(peerIdHex: String, nowSec: Double): List<RssiEst.TurnSample> {
        val deque = turnByPeer[peerIdHex] ?: return emptyList()
        deque.removeAll { nowSec - it.atSec > maxTurnAgeSec }
        return deque.map { RssiEst.TurnSample(headingDeg = it.headingDeg, rssiDbm = it.rssiDbm) }
    }

    /** Drops the previous turn so the next Find session starts from a clean 360°. */
    fun clearTurn(peerIdHex: String) {
        turnByPeer.remove(peerIdHex)
    }

    fun forget(peerIdHex: String) {
        rssiByPeer.remove(peerIdHex)
        turnByPeer.remove(peerIdHex)
        lastSeenMsByPeer.remove(peerIdHex)
    }

    fun clear() {
        rssiByPeer.clear()
        turnByPeer.clear()
        track.clear()
        lastSeenMsByPeer.clear()
    }

    /** Total retained RSSI samples (counters only; used by tests and the relay-stats honesty check). */
    fun rssiSampleCount(): Int = rssiByPeer.values.sumOf { it.size }
}
