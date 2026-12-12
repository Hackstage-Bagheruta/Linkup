package org.linkup.app.protocol

/**
 * PAIR-ACK (task `513d0bd2`): the responder-side "urgent pairing delivery" policy, a local policy with
 * **no wire change**. Ports the iOS fix from main (`LinkUpBLEManager.requestUrgentDelivery`,
 * `AppState.notePairingAckDelivered`, events `pairing_ack_queued` / `pairing_ack_tx_path` in
 * `docs/spec/LOG-v1-relay-counters.md`).
 *
 * ## What the verification found on Android (code lines, no iOS-style stranding)
 *
 * The Android responder answers a `FRIEND_REQ` by queueing a signed `FRIEND_ACK` for the initiator's
 * `user_id` (`LinkUpBleService.handleDirectControlFrame` -> `FriendReqOutcome.PromptAndAck` ->
 * `relayEngine.enqueueDirectFrame(outcome.ackFrame)`), then calls `gattClient.nudgeKnownPeers()`. That
 * nudge only walks `peerRegistry.snapshots()`, i.e. already-identified peers, so it does nothing for an
 * initiator that was never identified — the same *starting* condition as iOS. It is **not** stranded,
 * because `LinkUpGattClient.handleScanResult` starts an identity connect for *any* LinkUp advert whose
 * MAC is not yet mapped to a `user_id`:
 *
 * ```
 * if (cachedUserId == null) {
 *     if (retryPolicy.isAddressBackedOff(addr, now)) return@post
 *     ...
 *     if (!connectionController.tryAcquireIdentityConnect(now)) return@post
 *     startOutboundSession(device, rssi, knownUserId = null, overflowCandidate = overflowCandidate)
 * }
 * ```
 *
 * and that session drains the queued frame in the same connection once the `IDENTITY` read resolves
 * (`handleIdentityRead` -> `peerRegistry.onIdentityResolved(...)` -> `drainNextFrame()` ->
 * `relayEngine.eligibleFramesFor(peer)`). So an ACK *can* leave with no identified peripheral.
 *
 * ## What Android was actually missing (the real bug)
 *
 * Priority. Delivery rides the ordinary scan path, gated by the 3 s -> 6 s -> 12 s unknown-peer backoff
 * (`OutboundRetryPolicy.isAddressBackedOff`) and by the TE-1 identity-connect throttle
 * (`RelayConnectionController.tryAcquireIdentityConnect`), competing for
 * `BleSpec.MAX_OUTBOUND_CONNECTIONS` slots. In a busy festival the first identity connect to the
 * initiator can land after the ACK's 30 s TTL (`BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC`) has expired, which
 * is the field symptom "no 6-digit SAS appears".
 *
 * So, exactly like iOS: for [URGENT_WINDOW_MS] after a `FRIEND_REQ` (and again after the
 * `FRIEND_CONFIRM` for the RECEIPT, `SPEC.md §7.4`) the peer is *urgent*; while anything is urgent the
 * unknown-peer backoff and the identity throttle are replaced by [URGENT_RETRY_INTERVAL_MS], the scan is
 * restarted so a fresh advert arrives now, and the existing 4-connection cap is left untouched.
 *
 * Pure and clock-injected (no Android deps), so the urgency rules are unit tested in
 * `PairingAckPolicyTest`.
 */
class PairingAckPolicy(
    /** Monotonic milliseconds from the caller (`SystemClock.elapsedRealtime()` in the app). */
    private val nowMs: () -> Long = { 0L },
    /** Delivery budget for one pairing frame; the ACK TTL by default. */
    private val windowMs: Long = URGENT_WINDOW_MS,
) {
    /** A queued one-shot pairing frame we still owe a peer (`pairing_ack_queued`). */
    data class Queued(
        val msgIdHex: String,
        val hadIdentifiedLink: Boolean,
        val queuedAtMs: Long,
    )

    /** The frame left the phone (`pairing_ack_tx_path`); `msSinceReq` is queue -> last-chunk write ack. */
    data class Delivery(
        val path: String,
        val hadIdentifiedLink: Boolean,
        val msSinceReq: Long,
    )

    /**
     * Transport facts that decide whether a queued one-shot frame can leave right now; every field is a
     * counter or flag, never an identifier of the peer's location.
     */
    data class DeliveryContext(
        /** An `IDENTITY`-identified peripheral exists for the peer: the ordinary path works. */
        val hasIdentifiedLink: Boolean,
        val isTransportRunning: Boolean,
        /** Background (low duty cycle) scan mode. Always `false` on Android: see [LinkUpGattClient]. */
        val isBackgroundScanMode: Boolean,
        /** Outbound GATT sessions in flight (`SPEC.md §3.3` cap: [BleSpec.MAX_OUTBOUND_CONNECTIONS]). */
        val activeSessions: Int,
    ) {
        val freeSlots: Int get() = (BleSpec.MAX_OUTBOUND_CONNECTIONS - activeSessions).coerceAtLeast(0)
    }

    private val urgentUntilMsByPeer = HashMap<String, Long>()
    private val pendingByPeer = HashMap<String, Queued>()
    private val lastUrgentAttemptByAddressMs = HashMap<String, Long>()
    private var lastUrgentConnectAtMs: Long = Long.MIN_VALUE

    /**
     * Called right after a `FRIEND_ACK` for [peerIdHex] is queued. Opens the urgent window (or refreshes
     * it) and remembers the frame so [noteDelivered] can report the path. Returns the queued record.
     */
    fun noteAckQueued(peerIdHex: String, msgIdHex: String, hadIdentifiedLink: Boolean): Queued {
        startWindow(peerIdHex)
        val queued = Queued(msgIdHex = msgIdHex, hadIdentifiedLink = hadIdentifiedLink, queuedAtMs = nowMs())
        pendingByPeer[peerIdHex] = queued
        return queued
    }

    /** Opens (or refreshes) the urgent window without tracking a frame: the RECEIPT after `FRIEND_CONFIRM`. */
    fun startWindow(peerIdHex: String) {
        if (peerIdHex.isBlank()) return
        urgentUntilMsByPeer[peerIdHex] = nowMs() + windowMs
    }

    /** The frame we still owe [peerIdHex], if any. */
    fun pending(peerIdHex: String): Queued? = pendingByPeer[peerIdHex]

    /**
     * The transport confirmed the write of [msgIdHex] to [peerIdHex]: drops the window and reports the
     * delivery path. Returns null when the frame was not one we were tracking (e.g. a relayed ACK).
     */
    fun noteDelivered(peerIdHex: String, msgIdHex: String): Delivery? {
        val queued = pendingByPeer[peerIdHex] ?: return null
        if (queued.msgIdHex != msgIdHex) return null
        pendingByPeer.remove(peerIdHex)
        urgentUntilMsByPeer.remove(peerIdHex)
        return Delivery(
            // SPEC.md §3 has no notify/indicate path ("the sender is always the central"), so the only
            // implementable path is an identity connect, as on iOS.
            path = PATH_IDENTITY_CONNECT,
            hadIdentifiedLink = queued.hadIdentifiedLink,
            msSinceReq = (nowMs() - queued.queuedAtMs).coerceAtLeast(0L),
        )
    }

    /** True while [peerIdHex] still needs its pairing frame delivered. */
    fun isUrgent(peerIdHex: String): Boolean {
        val until = urgentUntilMsByPeer[peerIdHex] ?: return false
        if (nowMs() >= until) {
            urgentUntilMsByPeer.remove(peerIdHex)
            return false
        }
        return true
    }

    /** True when *some* peer is urgent: any LinkUp advert may become an identity connect right away. */
    fun hasUrgentDelivery(): Boolean {
        val now = nowMs()
        urgentUntilMsByPeer.entries.removeAll { now >= it.value }
        return urgentUntilMsByPeer.isNotEmpty()
    }

    /** The gate `LinkUpGattClient.handleScanResult` consults for an unidentified MAC. */
    fun shouldBypassUnknownPeerGate(): Boolean = hasUrgentDelivery()

    /**
     * Replaces the unknown-peer backoff + identity throttle while urgent: at most one identity connect per
     * [URGENT_RETRY_INTERVAL_MS] per address and globally (iOS `urgentDeliveryRetryInterval`). Records the
     * attempt when it returns true; the connection cap and the overflow limiter stay in force outside.
     */
    fun tryAcquireUrgentIdentityConnect(address: String): Boolean {
        val now = nowMs()
        val lastAddr = lastUrgentAttemptByAddressMs[address]
        if (lastAddr != null && now - lastAddr < URGENT_RETRY_INTERVAL_MS) return false
        if (lastUrgentConnectAtMs != Long.MIN_VALUE && now - lastUrgentConnectAtMs < URGENT_RETRY_INTERVAL_MS) {
            return false
        }
        lastUrgentAttemptByAddressMs[address] = now
        lastUrgentConnectAtMs = now
        return true
    }

    /** Drops one peer's window (its queue is drained) and forgets its attempt record. */
    fun clear(peerIdHex: String) {
        urgentUntilMsByPeer.remove(peerIdHex)
        pendingByPeer.remove(peerIdHex)
    }

    fun clearAll() {
        urgentUntilMsByPeer.clear()
        pendingByPeer.clear()
        lastUrgentAttemptByAddressMs.clear()
        lastUrgentConnectAtMs = Long.MIN_VALUE
    }

    /** Peers currently urgent, soonest deadline first (logs/tests only). */
    fun urgentPeers(): List<String> {
        val now = nowMs()
        return urgentUntilMsByPeer.entries
            .filter { now < it.value }
            .sortedBy { it.value }
            .map { it.key }
    }

    /** Remaining window for one peer in ms (0 when not urgent). */
    fun remainingMs(peerIdHex: String): Long {
        val until = urgentUntilMsByPeer[peerIdHex] ?: return 0L
        return (until - nowMs()).coerceAtLeast(0L)
    }

    companion object {
        /** The `FRIEND_ACK` TTL: an ACK that has not left by then expires in the outbox anyway. */
        const val URGENT_WINDOW_MS: Long = BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC * 1000L

        /** iOS `LinkUpBLEManager.urgentDeliveryRetryInterval`: urgent identity connects are rate limited. */
        const val URGENT_RETRY_INTERVAL_MS: Long = 1_000L

        /** `pairing_ack_tx_path` `path` values (LOG-v1). */
        const val PATH_SAME_LINK = "same-link"
        const val PATH_PULL = "pull"
        const val PATH_IDENTITY_CONNECT = "identity-connect"

        /** LOG-v1 event names, identical to iOS. */
        const val EVENT_ACK_QUEUED = "pairing_ack_queued"
        const val EVENT_ACK_TX_PATH = "pairing_ack_tx_path"
    }
}
