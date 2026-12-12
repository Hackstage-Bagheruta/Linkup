package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8

/**
 * Pure, deterministic outbound BLE retry/backoff & RPA-MAC staleness policy (LOW-4 RC-4).
 *
 * - Exponential backoff on consecutive outbound connect/discover/write failures:
 *   3 s -> 6 s -> 12 s (capped at 12 s), reset to 0 on clean session drain/success.
 * - Filters out backed-off addresses and stale rotated RPA MACs (> 60 s since last scan)
 *   so `nudgeKnownPeers()` never burns a 15 s GATT session slot on expired addresses.
 * - Computes coalesced retry timer delays so outbound delivery recovers without relying
 *   on throttled Android 14-17 `onScanResult` callbacks.
 */
class OutboundRetryPolicy(
    val backoffScheduleMs: LongArray = DEFAULT_BACKOFF_SCHEDULE_MS,
    val retryTimerPadMs: Long = DEFAULT_RETRY_TIMER_PAD_MS,
    val reDrainDelayMs: Long = DEFAULT_REDRAIN_DELAY_MS,
    val staleRpaMaxAgeMs: Long = DEFAULT_STALE_RPA_MAX_AGE_MS,
) {
    private val failedAddressUntilMs = HashMap<String, Long>()
    private val consecutiveFailuresByKey = HashMap<String, Int>()

    private fun keyFor(userId: Bytes8?, address: String): String =
        userId?.toHex() ?: "addr:$address"

    /**
     * Records an outbound session failure (GATT 133/147/19, timeout, discover/write failure)
     * and returns the applied backoff duration in ms (3 s -> 6 s -> 12 s cap).
     */
    @Synchronized
    fun recordFailure(userId: Bytes8?, address: String, nowMs: Long): Long {
        val key = keyFor(userId, address)
        val count = (consecutiveFailuresByKey[key] ?: 0) + 1
        consecutiveFailuresByKey[key] = count
        val idx = (count - 1).coerceIn(0, backoffScheduleMs.lastIndex)
        val backoffMs = backoffScheduleMs[idx]
        val until = nowMs + backoffMs
        val prev = failedAddressUntilMs[address] ?: 0L
        failedAddressUntilMs[address] = maxOf(prev, until)
        return backoffMs
    }

    /** Clears failure streak and address backoff after a successful connection/drain. */
    @Synchronized
    fun recordSuccess(userId: Bytes8?, address: String) {
        consecutiveFailuresByKey.remove(keyFor(userId, address))
        consecutiveFailuresByKey.remove("addr:$address")
        failedAddressUntilMs.remove(address)
    }

    @Synchronized
    fun consecutiveFailures(userId: Bytes8?, address: String): Int =
        consecutiveFailuresByKey[keyFor(userId, address)] ?: 0

    @Synchronized
    fun addressBackoffRemainingMs(address: String, nowMs: Long): Long {
        val until = failedAddressUntilMs[address] ?: return 0L
        val rem = until - nowMs
        if (rem <= 0L) {
            failedAddressUntilMs.remove(address)
            return 0L
        }
        return rem
    }

    @Synchronized
    fun isAddressBackedOff(address: String, nowMs: Long): Boolean =
        addressBackoffRemainingMs(address, nowMs) > 0L

    fun isAddressStale(lastSeenMs: Long, nowMs: Long): Boolean =
        (nowMs - lastSeenMs) > staleRpaMaxAgeMs

    /**
     * Selects eligible known peers for immediate outbound connection, respecting:
     * - active connection cap (`maxConnections`)
     * - active session de-duplication (`activeAddresses`)
     * - per-address failure backoff (`failedAddressUntilMs`)
     * - RPA MAC freshness (`<= 60 s` since last scan)
     * - `peerRegistry.canConnectForTransfer(peerId, hasEligibleFrames)`
     */
    @Synchronized
    fun selectNudgeCandidates(
        peers: List<PeerSnapshot>,
        activeAddresses: Set<String>,
        hasEligibleFrames: (Bytes8) -> Boolean,
        canConnectForTransfer: (Bytes8, Boolean) -> Boolean,
        maxConnections: Int,
        nowMs: Long,
    ): List<PeerSnapshot> {
        val slotsLeft = maxConnections - activeAddresses.size
        if (slotsLeft <= 0) return emptyList()

        val selected = ArrayList<PeerSnapshot>(slotsLeft)
        for (peer in peers) {
            if (selected.size >= slotsLeft) break
            if (activeAddresses.contains(peer.latestAddress)) continue
            if (isAddressStale(peer.lastSeenMs, nowMs)) continue
            if (isAddressBackedOff(peer.latestAddress, nowMs)) continue
            val hasWork = hasEligibleFrames(peer.userId)
            if (!canConnectForTransfer(peer.userId, hasWork)) continue
            selected.add(peer)
        }
        return selected
    }

    /**
     * Returns the delay (ms) until the earliest backed-off (`rem > 0`) non-stale, non-blocked
     * peer with eligible frames becomes retryable, or null if no failure-backoff timer is needed.
     *
     * Peers with `rem == 0` are intentionally skipped here so Demo-Obstacle-blocked or 10 s
     * normal-cooldown peers never trigger a 250 ms spin loop (`attemptDrainKnownPeers` already
     * connects ready peers immediately, and `closeNow` schedules the one-shot 250 ms post-disconnect
     * re-drain directly).
     */
    @Synchronized
    fun nextRetryDelayMs(
        peers: List<PeerSnapshot>,
        activeAddresses: Set<String>,
        hasEligibleFrames: (Bytes8) -> Boolean,
        isBlocked: (Bytes8) -> Boolean = { false },
        nowMs: Long,
    ): Long? {
        var earliest: Long? = null
        for (peer in peers) {
            if (activeAddresses.contains(peer.latestAddress)) continue
            if (isAddressStale(peer.lastSeenMs, nowMs)) continue
            if (isBlocked(peer.userId)) continue
            if (!hasEligibleFrames(peer.userId)) continue
            val rem = addressBackoffRemainingMs(peer.latestAddress, nowMs)
            if (rem <= 0L) continue
            val delay = rem + retryTimerPadMs
            if (earliest == null || delay < earliest) {
                earliest = delay
            }
        }
        return earliest
    }

    /**
     * cefc2ff4: an iOS overflow advert matched but GATT discovery found no SERVICE_LINKUP.
     * That is an unrelated Apple app, not a LinkUp iPhone; do not retry the same address for
     * 10 minutes. The overflow filter is a broad hint (128 bits are shared by all apps).
     */
    @Synchronized
    fun recordOverflowMiss(address: String, nowMs: Long): Long {
        val until = nowMs + OVERFLOW_MISS_BACKOFF_MS
        val prev = failedAddressUntilMs[address] ?: 0L
        failedAddressUntilMs[address] = maxOf(prev, until)
        return OVERFLOW_MISS_BACKOFF_MS
    }

    @Synchronized
    fun clearAll() {
        failedAddressUntilMs.clear()
        consecutiveFailuresByKey.clear()
    }

    companion object {
        val DEFAULT_BACKOFF_SCHEDULE_MS = longArrayOf(3_000L, 6_000L, 12_000L)
        const val DEFAULT_RETRY_TIMER_PAD_MS = 200L
        const val DEFAULT_REDRAIN_DELAY_MS = 250L
        const val DEFAULT_STALE_RPA_MAX_AGE_MS = 60_000L
        const val OVERFLOW_MISS_BACKOFF_MS = 10 * 60 * 1000L

        fun shouldRefreshGattCache(reason: String): Boolean =
            reason == "missing_linkup_chars" ||
                reason.startsWith("discover_failed") ||
                reason == "gatt_error_133"

        fun isErrorDisconnectReason(reason: String): Boolean =
            reason.startsWith("gatt_error_") ||
                reason == "timeout" ||
                reason.startsWith("discover_") ||
                reason == "missing_linkup_chars" ||
                reason.startsWith("write_failed_") ||
                reason == "write_start_failed" ||
                reason.startsWith("identity_read_") ||
                reason == "connect_null"
    }
}
