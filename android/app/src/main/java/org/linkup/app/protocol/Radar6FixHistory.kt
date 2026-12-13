package org.linkup.app.protocol

/**
 * RADAR-6 r6 RAM-only fix history for one phone's own fixes and every paired peer.
 *
 * Holds the last ~10 s of samples (plus the newest sample while it is still inside its TTL), so
 * [smoothFixes][Radar6.smoothFixes] can do the weighted average without any caller keeping
 * parallel lists. All smoothing math lives in [Radar6]; this class only stores and prunes.
 *
 * Privacy: RAM only. Nothing here is persisted, written to disk, put in SharedPreferences,
 * uploaded, or included in any map/packet. It disappears with the process.
 *
 * Thread-safe: the BLE service will call this from its own thread while the UI reads it.
 */
class Radar6FixHistory {
    private val ownSamples = ArrayList<Radar6.Fix>()
    private val peerSamples = HashMap<String, MutableList<Radar6.Fix>>()

    /** Adds one own-fix sample (local seconds). */
    @Synchronized
    fun add(lat: Double, lon: Double, accuracyM: Double, atSec: Long) {
        addSample(ownSamples, lat, lon, accuracyM, atSec)
    }

    /** Adds one peer sample keyed by userId hex. */
    @Synchronized
    fun add(peerId: String, lat: Double, lon: Double, accuracyM: Double, atSec: Long) {
        addSample(peerSamples.getOrPut(peerId) { ArrayList<Radar6.Fix>() }, lat, lon, accuracyM, atSec)
    }

    /** Smoothed own position; delegates the math to [Radar6.smoothFixes]. */
    @Synchronized
    fun smoothed(nowSec: Long, maxAgeSec: Long = Radar6.PEER_FIX_TTL_SEC): Radar6.SmoothedFix? =
        Radar6.smoothFixes(ownSamples.toList(), nowSec, maxAgeSec)

    /** Smoothed per-peer position; null when the peer has no usable fix. */
    @Synchronized
    fun smoothed(
        peerId: String,
        nowSec: Long,
        maxAgeSec: Long = Radar6.PEER_FIX_TTL_SEC,
    ): Radar6.SmoothedFix? {
        val samples = peerSamples[peerId] ?: return null
        return Radar6.smoothFixes(samples.toList(), nowSec, maxAgeSec)
    }

    /** Immutable copy of the own history, oldest first (for `plotR6(ownHistory = ...)`). */
    @Synchronized
    fun ownHistory(): List<Radar6.Fix> = ownSamples.toList()

    /** Immutable copy of one peer's history, oldest first (for `plotR6(peerHistory = ...)`). */
    @Synchronized
    fun history(peerId: String): List<Radar6.Fix> = peerSamples[peerId]?.toList() ?: emptyList()

    /** Drops one peer's samples (friend removed, Find session ended, peer out of range). */
    @Synchronized
    fun clear(peerId: String) {
        peerSamples.remove(peerId)
    }

    /** Drops everything (sharing toggled off, app backgrounded by policy, radar closed). */
    @Synchronized
    fun clearAll() {
        ownSamples.clear()
        peerSamples.clear()
    }

    private fun addSample(
        samples: MutableList<Radar6.Fix>,
        lat: Double,
        lon: Double,
        accuracyM: Double,
        atSec: Long,
    ) {
        if (!lat.isFinite() || !lon.isFinite() || !accuracyM.isFinite() || accuracyM <= 0.0) return
        samples.add(Radar6.Fix(lat = lat, lon = lon, accuracyM = accuracyM, at = atSec))
        // Oldest first, then keep only the samples inside the smoothing window before the newest.
        // The newest sample is the anchor and is therefore always kept, even if it is old: the
        // TTL is enforced later by Radar6.smoothFixes(maxAgeSec = ...).
        samples.sortBy { it.at }
        val newestAt = samples.last().at
        samples.removeAll { it.at < newestAt - HISTORY_WINDOW_SEC }
        while (samples.size > MAX_SAMPLES) samples.removeAt(0)
    }

    companion object {
        /** Same history horizon as the r6 smoothing window. */
        const val HISTORY_WINDOW_SEC = Radar6.SMOOTH_WINDOW_SEC

        /** Hard RAM cap per key even if a caller ticks faster than expected. */
        const val MAX_SAMPLES = 64
    }
}
