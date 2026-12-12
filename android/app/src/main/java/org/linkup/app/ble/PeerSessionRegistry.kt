package org.linkup.app.ble

import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.PeerIdentity

/**
 * Tracks discovered BLE peers keyed by stable [Bytes8] user_id across RPA MAC rotations (§3.2),
 * paired friends (§8.1), 10 s reconnect cooldowns (§3.3), and optional Demo Obstacle Filter.
 */
data class PeerSnapshot(
    val userId: Bytes8,
    val displayName: String,
    val latestAddress: String,
    val lastRssi: Int,
    val lastSeenMs: Long,
    val isPaired: Boolean,
)

class PeerSessionRegistry(
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private class PeerRecord(
        val userId: Bytes8,
        var displayName: String,
        var latestAddress: String,
        var lastRssi: Int,
        var lastSeenMs: Long,
        var cooldownUntilMs: Long = 0L,
        var hasNewEligibleFrame: Boolean = true,
    )

    private val addressToUserId = HashMap<String, Bytes8>()
    private val peers = LinkedHashMap<Bytes8, PeerRecord>()
    private val pairedFriends = LinkedHashMap<Bytes8, String>()
    private val blockedPeers = HashSet<Bytes8>()

    @Synchronized
    fun userIdForAddress(address: String): Bytes8? = addressToUserId[address]

    @Synchronized
    fun onIdentityResolved(address: String, identity: PeerIdentity, rssi: Int = -60) {
        val now = clockMs()
        addressToUserId[address] = identity.userId
        val existing = peers[identity.userId]
        if (existing == null) {
            peers[identity.userId] = PeerRecord(
                userId = identity.userId,
                displayName = identity.displayName,
                latestAddress = address,
                lastRssi = rssi,
                lastSeenMs = now,
                cooldownUntilMs = 0L,
                hasNewEligibleFrame = true,
            )
        } else {
            existing.displayName = identity.displayName
            existing.latestAddress = address
            existing.lastRssi = rssi
            existing.lastSeenMs = now
        }
    }

    @Synchronized
    fun onScanSeen(address: String, rssi: Int): Bytes8? {
        val now = clockMs()
        val uid = addressToUserId[address] ?: return null
        peers[uid]?.let {
            it.latestAddress = address
            it.lastRssi = rssi
            it.lastSeenMs = now
        }
        return uid
    }

    /** §3.3: 10 s cooldown after draining a peer unless a new eligible frame arrives. */
    @Synchronized
    fun onPeerDrained(userId: Bytes8) {
        val now = clockMs()
        peers[userId]?.let {
            it.cooldownUntilMs = now + BleSpec.PEER_COOLDOWN_MS
            it.hasNewEligibleFrame = false
        }
    }

    /** Short backoff after a failed connection attempt to avoid GATT 133 tight loops. */
    @Synchronized
    fun onPeerConnectFailed(userId: Bytes8?, backoffMs: Long = 3_000L) {
        if (userId == null) return
        val now = clockMs()
        peers[userId]?.let {
            it.cooldownUntilMs = maxOf(it.cooldownUntilMs, now + backoffMs)
            it.hasNewEligibleFrame = false
        }
    }

    @Synchronized
    fun onNewFrameQueued() {
        for (p in peers.values) {
            p.hasNewEligibleFrame = true
        }
    }

    @Synchronized
    fun canConnectForTransfer(userId: Bytes8, hasEligibleFrames: Boolean): Boolean {
        if (!hasEligibleFrames) return false
        if (blockedPeers.contains(userId)) return false
        val rec = peers[userId] ?: return true
        val now = clockMs()
        return rec.hasNewEligibleFrame || now >= rec.cooldownUntilMs
    }

    @Synchronized
    fun isBlocked(userId: Bytes8): Boolean = blockedPeers.contains(userId)

    @Synchronized
    fun setBlocked(userId: Bytes8, blocked: Boolean) {
        if (blocked) blockedPeers.add(userId) else blockedPeers.remove(userId)
    }

    @Synchronized
    fun blockedPeerIds(): Set<Bytes8> = HashSet(blockedPeers)

    @Synchronized
    fun pairFriend(userId: Bytes8, displayName: String) {
        pairedFriends[userId] = displayName
    }

    @Synchronized
    fun pairedFriends(): Map<Bytes8, String> = LinkedHashMap(pairedFriends)

    /** §6.3: Resolve user_id -> paired friend name or IDENTITY name, else null (caller uses shortHex). */
    @Synchronized
    fun resolveDisplayName(userId: Bytes8): String? =
        pairedFriends[userId] ?: peers[userId]?.displayName

    @Synchronized
    fun snapshots(): List<PeerSnapshot> = peers.values.map {
        PeerSnapshot(
            userId = it.userId,
            displayName = pairedFriends[it.userId] ?: it.displayName,
            latestAddress = it.latestAddress,
            lastRssi = it.lastRssi,
            lastSeenMs = it.lastSeenMs,
            isPaired = pairedFriends.containsKey(it.userId),
        )
    }
}
