package org.linkup.app.ble

import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.ExistingFriendKeys
import org.linkup.app.protocol.PeerIdentity
import org.linkup.app.signal.Cal2RssiTracker
import org.linkup.app.signal.DirectionEstimate
import org.linkup.app.signal.DirectionReliability
import org.linkup.app.signal.ProximityBucket
import org.linkup.app.signal.RssiBandClassifier

/**
 * Tracks discovered BLE peers keyed by stable [Bytes8] user_id across RPA MAC rotations (§3.2),
 * per-peer 1D Kalman RSSI filtering (core/signal Q=0.125 R=4.0), paired friends (§8.1),
 * 10 s reconnect cooldowns (§3.3), and optional Demo Obstacle Filter.
 */
data class PairedFriendRecord(
    val userId: Bytes8,
    val displayName: String,
    val pairedAtMs: Long,
)

data class PeerSnapshot(
    val userId: Bytes8,
    val displayName: String,
    val latestAddress: String,
    val lastRssi: Int,
    val filteredRssiDbm: Double,
    val distanceM: Double,
    val proximity: ProximityBucket,
    /** RADAR-1: null when no reliable bearing exists; never a made-up azimuth. */
    val bearingDeg: Double?,
    val directionReliable: Boolean,
    val lastSeenMs: Long,
    val isPaired: Boolean,
    val proximityLabel: String = RssiBandClassifier.formatDisplay(proximity, distanceM),
    /** RADAR-3: GPS/NET distance from a paired friend's LOC fix (null = use RSSI radius). */
    val radarDistanceM: Double? = null,
    /** RADAR-3 r5: bearing drawn with an uncertainty wedge ("~"); never for UWB. */
    val approximate: Boolean = false,
    /** RADAR-3 r5: wedge half-angle in degrees (`asin(combined / distance)`). */
    val uncertaintyDeg: Double? = null,
)

class PeerSessionRegistry(
    private val clockMs: () -> Long = { System.currentTimeMillis() },
    private val friendStore: PairedFriendStore? = null,
) {
    private class PeerRecord(
        val userId: Bytes8,
        var displayName: String,
        var latestAddress: String,
        var lastRssi: Int,
        var lastSeenMs: Long,
        var cooldownUntilMs: Long = 0L,
        var hasNewEligibleFrame: Boolean = true,
        val rssiTracker: Cal2RssiTracker = Cal2RssiTracker(),
        var direction: DirectionEstimate? = null,
    ) {
        fun recordRssi(rssi: Int, nowMs: Long) {
            lastRssi = rssi
            lastSeenMs = nowMs
            rssiTracker.update(rssi.toDouble(), nowMs / 1000.0)
        }
    }

    private val addressToUserId = HashMap<String, Bytes8>()
    private val peers = LinkedHashMap<Bytes8, PeerRecord>()
    private val pairedFriends = LinkedHashMap<Bytes8, String>()
    private val pairedAtMsByUser = HashMap<Bytes8, Long>()
    private val pairedKeysByUser = HashMap<Bytes8, ByteArray>()
    private val pairedEd25519PubByUser = HashMap<Bytes8, ByteArray>()
    private val pairedX25519PubByUser = HashMap<Bytes8, ByteArray>()
    private val blockedPeers = HashSet<Bytes8>()

    /**
     * RADAR-PRECISION F4: optional observer for the RAW RSSI of one scan advertisement, called
     * with the resolved user_id and the advert timestamp. RAM only (never persisted); the service
     * uses it to stamp body-turn samples with the heading at advert time.
     */
    var onAdvertRssi: ((userId: Bytes8, rssi: Int, atMs: Long) -> Unit)? = null

    init {
        friendStore?.all()?.forEach { rec ->
            pairedFriends[rec.userId] = rec.displayName
            pairedAtMsByUser[rec.userId] = rec.pairedAtMs
            rec.pairingKeyBytes?.let { pairedKeysByUser[rec.userId] = it.copyOf() }
            rec.ed25519Pub?.let { pairedEd25519PubByUser[rec.userId] = it.copyOf() }
            rec.x25519Pub?.let { pairedX25519PubByUser[rec.userId] = it.copyOf() }
        }
    }

    @Synchronized
    fun userIdForAddress(address: String): Bytes8? = addressToUserId[address]

    @Synchronized
    fun onIdentityResolved(address: String, identity: PeerIdentity, rssi: Int = -60) {
        val now = clockMs()
        addressToUserId[address] = identity.userId
        val existing = peers[identity.userId]
        if (existing == null) {
            val rec = PeerRecord(
                userId = identity.userId,
                displayName = identity.displayName,
                latestAddress = address,
                lastRssi = rssi,
                lastSeenMs = now,
                cooldownUntilMs = 0L,
                hasNewEligibleFrame = true,
            )
            rec.recordRssi(rssi, now)
            peers[identity.userId] = rec
        } else {
            existing.displayName = identity.displayName
            existing.latestAddress = address
            existing.recordRssi(rssi, now)
        }
    }

    @Synchronized
    fun onScanSeen(address: String, rssi: Int): Bytes8? {
        val now = clockMs()
        val uid = addressToUserId[address] ?: return null
        peers[uid]?.let {
            it.latestAddress = address
            it.recordRssi(rssi, now)
        }
        // F4: after the record, so a listener can never see half-updated state.
        onAdvertRssi?.invoke(uid, rssi, now)
        return uid
    }

    /**
     * RADAR-1: feeds a measured direction (UWB now/future, GPS when both accuracies allow).
     * The reliability gate is evaluated against the live distance when snapshots are built.
     */
    @Synchronized
    fun setPeerDirection(userId: Bytes8, estimate: DirectionEstimate) {
        peers[userId]?.direction = estimate
    }

    /** Clears a previously reliable direction when the source goes away or becomes stale. */
    @Synchronized
    fun clearPeerDirection(userId: Bytes8) {
        peers[userId]?.direction = null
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
    fun pairFriend(
        userId: Bytes8,
        displayName: String,
        pairingKeyBytes: ByteArray? = null,
        ed25519Pub: ByteArray? = null,
        x25519Pub: ByteArray? = null,
    ) {
        val pairedAt = pairedAtMsByUser.getOrPut(userId) { clockMs() }
        pairedFriends[userId] = displayName
        if (pairingKeyBytes != null) {
            pairedKeysByUser[userId] = pairingKeyBytes.copyOf()
        }
        if (ed25519Pub != null) {
            pairedEd25519PubByUser[userId] = ed25519Pub.copyOf()
        }
        if (x25519Pub != null) {
            pairedX25519PubByUser[userId] = x25519Pub.copyOf()
        }
        friendStore?.upsert(
            userId = userId,
            displayName = displayName,
            pairedAtMs = pairedAt,
            pairingKeyBytes = pairedKeysByUser[userId],
            ed25519Pub = pairedEd25519PubByUser[userId],
            x25519Pub = pairedX25519PubByUser[userId],
        )
    }

    /**
     * LOW-3 (edc5db89): Remove [userId] from paired friends and wipe associated local
     * pairing keys (in-memory + persisted [PairedFriendStore]).
     * Leaves live BLE scan [peers] intact (so nearby peer renders as non-paired) and
     * leaves message history / §6.1 dedup set untouched.
     */
    @Synchronized
    fun removeFriend(userId: Bytes8): Boolean {
        val existed = pairedFriends.remove(userId) != null
        pairedAtMsByUser.remove(userId)
        pairedKeysByUser.remove(userId)?.fill(0)
        pairedEd25519PubByUser.remove(userId)?.fill(0)
        pairedX25519PubByUser.remove(userId)?.fill(0)
        val removedFromStore = friendStore?.remove(userId) ?: false
        return existed || removedFromStore
    }

    @Synchronized
    fun isPaired(userId: Bytes8): Boolean = pairedFriends.containsKey(userId)

    @Synchronized
    fun pairingKeyFor(userId: Bytes8): ByteArray? = pairedKeysByUser[userId]?.copyOf()

    @Synchronized
    fun friendKeysFor(userId: Bytes8): ExistingFriendKeys? {
        if (!pairedFriends.containsKey(userId)) return null
        return ExistingFriendKeys(
            ed25519Pub = pairedEd25519PubByUser[userId]?.copyOf(),
            x25519Pub = pairedX25519PubByUser[userId]?.copyOf(),
        )
    }

    @Synchronized
    fun pairedFriends(): Map<Bytes8, String> = LinkedHashMap(pairedFriends)

    @Synchronized
    fun pairedFriendRecords(): List<PairedFriendRecord> =
        pairedFriends.entries.map { (uid, name) ->
            PairedFriendRecord(
                userId = uid,
                displayName = name,
                pairedAtMs = pairedAtMsByUser[uid] ?: 0L,
            )
        }

    /** §6.3: Resolve user_id -> paired friend name or IDENTITY name, else null (caller uses shortHex). */
    @Synchronized
    fun resolveDisplayName(userId: Bytes8): String? =
        pairedFriends[userId] ?: peers[userId]?.displayName

    @Synchronized
    fun snapshots(): List<PeerSnapshot> {
        val nowSec = clockMs() / 1000.0
        return peers.values.map {
            val filtRssi = it.rssiTracker.filteredRssiDbm() ?: it.lastRssi.toDouble()
            val dist = it.rssiTracker.distanceMeters()
            val prox = it.rssiTracker.bandAt(nowSec)
            val label = RssiBandClassifier.formatDisplay(prox, dist)
            // RADAR-1: only publish a bearing when the source is reliable at the live distance.
            val direction = it.direction
            val reliable = direction?.let { estimate ->
                DirectionReliability.isReliable(estimate.copy(distanceM = dist))
            } == true
            PeerSnapshot(
                userId = it.userId,
                displayName = pairedFriends[it.userId] ?: it.displayName,
                latestAddress = it.latestAddress,
                lastRssi = it.lastRssi,
                filteredRssiDbm = filtRssi,
                distanceM = dist,
                proximity = prox,
                bearingDeg = if (reliable) direction?.bearingDeg else null,
                directionReliable = reliable,
                lastSeenMs = it.lastSeenMs,
                isPaired = pairedFriends.containsKey(it.userId),
                proximityLabel = label,
            )
        }
    }

}
