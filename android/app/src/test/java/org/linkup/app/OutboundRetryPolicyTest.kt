package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.OutboundRetryPolicy
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.PeerIdentity
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener

/**
 * LOW-4 (1b44f053) RC-4 Android outbound asymmetry regression tests:
 * - Exponential connect-failure backoff (3 s -> 6 s -> 12 s cap) & reset on success
 * - Scheduled retry timer recovers outbound after GATT 133/147/19 without new scan callbacks
 *   while inbound reception continues cleanly
 * - Mid-disconnect queued frame triggers immediate re-drain after closeNow("drain_complete")
 * - nudgeKnownPeers skips backed-off addresses and stale RPA MACs (> 60 s) without blocking relays
 * - Best-effort gatt.refresh() triggers on missing_linkup_chars / discover_failed / gatt_error_133
 */
class OutboundRetryPolicyTest {

    private fun id(hex: String): Bytes8 = Bytes8.fromHex(hex)

    @Test
    fun exponentialBackoffProgresses3s6s12sCapAndResetsOnSuccess() {
        val policy = OutboundRetryPolicy()
        val peer = id("b2b2b2b2b2b2b2b2")
        val addr = "AA:BB:CC:DD:EE:01"

        assertEquals(3_000L, policy.recordFailure(peer, addr, 10_000L))
        assertEquals(1, policy.consecutiveFailures(peer, addr))
        assertTrue(policy.isAddressBackedOff(addr, 12_999L))
        assertFalse(policy.isAddressBackedOff(addr, 13_000L))

        assertEquals(6_000L, policy.recordFailure(peer, addr, 13_200L))
        assertEquals(2, policy.consecutiveFailures(peer, addr))

        assertEquals(12_000L, policy.recordFailure(peer, addr, 19_400L))
        assertEquals(3, policy.consecutiveFailures(peer, addr))

        // Capped at 12 s
        assertEquals(12_000L, policy.recordFailure(peer, addr, 32_000L))
        assertEquals(4, policy.consecutiveFailures(peer, addr))

        // Reset on clean drain/success
        policy.recordSuccess(peer, addr)
        assertEquals(0, policy.consecutiveFailures(peer, addr))
        assertFalse(policy.isAddressBackedOff(addr, 32_500L))
        assertEquals(3_000L, policy.recordFailure(peer, addr, 33_000L))
    }

    @Test
    fun inboundOkWhileOutboundHitsGatt133RecoversViaScheduledRetryWithoutNewScan() {
        var nowMs = 1_797_080_000_000L
        val ownId = id("a1a1a1a1a1a1a1a1")
        val peerB = id("b2b2b2b2b2b2b2b2")
        val addrB = "11:22:33:44:55:66"

        val registry = PeerSessionRegistry(clockMs = { nowMs })
        registry.onIdentityResolved(addrB, PeerIdentity(peerB, "Phone B"), rssi = -58)

        val deliveredInbound = mutableListOf<String>()
        val engine = RelayEngine(
            ownUserId = ownId,
            orgKeyStore = OrgKeyStore(),
            clockSec = { nowMs / 1000L },
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    deliveredInbound.add(frame.msgText ?: "")
                }
            },
        )
        val policy = OutboundRetryPolicy()

        // 1. Inbound frame from B delivers cleanly
        val inbound = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0,
            hopCount = 0,
            maxHops = 2,
            msgId = id("1111111111111111"),
            createdAt = nowMs / 1000L,
            ttlSec = 3600,
            srcId = peerB,
            dstId = ownId,
            hopTrace = emptyList(),
            payload = "Hi from iPhone B".toByteArray(Charsets.UTF_8),
        )
        engine.onReceiveRaw(FrameCodec.encode(inbound))
        assertEquals(listOf("Hi from iPhone B"), deliveredInbound)

        // 2. Outbound reply queued, first attempt hits gatt_error_133 -> 3 s backoff
        engine.originateMessage(dstUserId = peerB, text = "Reply from Android A", needsReceipt = true)
        val backoff = policy.recordFailure(peerB, addrB, nowMs)
        assertEquals(3_000L, backoff)
        registry.onPeerConnectFailed(peerB, backoff)

        // During backoff: nudgeKnownPeers skips B, retry timer is scheduled for +3.2 s
        val duringBackoff = policy.selectNudgeCandidates(
            peers = registry.snapshots(),
            activeAddresses = emptySet(),
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            canConnectForTransfer = { uid, hasWork -> registry.canConnectForTransfer(uid, hasWork) },
            maxConnections = 4,
            nowMs = nowMs + 1_000L,
        )
        assertTrue(duringBackoff.isEmpty())
        val retryDelay = policy.nextRetryDelayMs(
            peers = registry.snapshots(),
            activeAddresses = emptySet(),
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            nowMs = nowMs,
        )
        assertEquals(3_200L, retryDelay)

        // 3. No new onScanResult arrives; retry timer fires at +3.2 s -> B is selected & eligible!
        nowMs += retryDelay!!
        val afterBackoff = policy.selectNudgeCandidates(
            peers = registry.snapshots(),
            activeAddresses = emptySet(),
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            canConnectForTransfer = { uid, hasWork -> registry.canConnectForTransfer(uid, hasWork) },
            maxConnections = 4,
            nowMs = nowMs,
        )
        assertEquals(listOf(peerB), afterBackoff.map { it.userId })
    }

    @Test
    fun frameQueuedDuringDisconnectGraceWindowReDrainsImmediatelyAfterCloseNow() {
        var nowMs = 1_797_080_000_000L
        val ownId = id("a1a1a1a1a1a1a1a1")
        val peerB = id("b2b2b2b2b2b2b2b2")
        val addrB = "11:22:33:44:55:66"

        val registry = PeerSessionRegistry(clockMs = { nowMs })
        registry.onIdentityResolved(addrB, PeerIdentity(peerB, "Phone B"), rssi = -60)
        val engine = RelayEngine(ownUserId = ownId, orgKeyStore = OrgKeyStore(), clockSec = { nowMs / 1000L })
        val policy = OutboundRetryPolicy()

        // Prior session finished draining -> entered 10 s cooldown & 500 ms disconnectGracefully
        registry.onPeerDrained(peerB)
        val activeDuringGrace = setOf(addrB)

        // User sends a new message during the 500 ms disconnectGracefully window
        nowMs += 150L
        engine.originateMessage(dstUserId = peerB, text = "Second message mid-disconnect", needsReceipt = true)
        registry.onNewFrameQueued()

        // While still in activeSessions, nudge skips addrB
        val skippedDuringGrace = policy.selectNudgeCandidates(
            peers = registry.snapshots(),
            activeAddresses = activeDuringGrace,
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            canConnectForTransfer = { uid, hasWork -> registry.canConnectForTransfer(uid, hasWork) },
            maxConnections = 4,
            nowMs = nowMs,
        )
        assertTrue(skippedDuringGrace.isEmpty())

        // closeNow("drain_complete") removes addrB from activeSessions -> peer is immediately eligible for
        // one-shot 250 ms re-drain scheduled by closeNow(), while nextRetryDelayMs returns null (no spin loop).
        nowMs += 350L
        assertTrue(engine.hasEligibleFramesFor(peerB))
        assertTrue(registry.canConnectForTransfer(peerB, true))
        assertNull(
            policy.nextRetryDelayMs(
                peers = registry.snapshots(),
                activeAddresses = emptySet(),
                hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
                isBlocked = { registry.isBlocked(it) },
                nowMs = nowMs,
            ),
        )

        val candidates = policy.selectNudgeCandidates(
            peers = registry.snapshots(),
            activeAddresses = emptySet(),
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            canConnectForTransfer = { uid, hasWork -> registry.canConnectForTransfer(uid, hasWork) },
            maxConnections = 4,
            nowMs = nowMs + OutboundRetryPolicy.DEFAULT_REDRAIN_DELAY_MS,
        )
        assertEquals(listOf(peerB), candidates.map { it.userId })
    }

    @Test
    fun blockedOrNormalCooldownPeerNeverTriggersSpinLoopInNextRetryDelayMs() {
        val nowMs = 1_797_080_000_000L
        val ownId = id("a1a1a1a1a1a1a1a1")
        val blockedPeer = id("b2b2b2b2b2b2b2b2")
        val cooldownPeer = id("c3c3c3c3c3c3c3c3")

        val registry = PeerSessionRegistry(clockMs = { nowMs })
        registry.onIdentityResolved("BB:00:00:00:00:01", PeerIdentity(blockedPeer, "Blocked"), rssi = -60)
        registry.onIdentityResolved("CC:00:00:00:00:02", PeerIdentity(cooldownPeer, "Cooldown"), rssi = -60)
        registry.setBlocked(blockedPeer, true)
        registry.onPeerDrained(cooldownPeer) // enters normal 10 s §3.3 cooldown (hasNewEligibleFrame = false)

        val engine = RelayEngine(ownUserId = ownId, orgKeyStore = OrgKeyStore(), clockSec = { nowMs / 1000L })
        engine.originateMessage(dstUserId = blockedPeer, text = "Blocked msg", needsReceipt = true)
        // Do NOT call onNewFrameQueued on cooldownPeer: simulate normal 10 s cooldown with rem == 0
        val policy = OutboundRetryPolicy()
        // Even if blockedPeer also had a failure backoff, isBlocked must suppress retry scheduling
        policy.recordFailure(blockedPeer, "BB:00:00:00:00:01", nowMs)

        assertNull(
            policy.nextRetryDelayMs(
                peers = registry.snapshots(),
                activeAddresses = emptySet(),
                hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
                isBlocked = { registry.isBlocked(it) },
                nowMs = nowMs + 100L,
            ),
        )
    }

    @Test
    fun staleRpaMacOlderThan60sIsSkippedWhileFreshRelayIsSelected() {
        var nowMs = 1_797_080_000_000L
        val ownId = id("a1a1a1a1a1a1a1a1")
        val stalePeer = id("b2b2b2b2b2b2b2b2")
        val backedOffPeer = id("c3c3c3c3c3c3c3c3")
        val freshRelay = id("d4d4d4d4d4d4d4d4")

        val registry = PeerSessionRegistry(clockMs = { nowMs })
        registry.onIdentityResolved("AA:00:00:00:00:01", PeerIdentity(stalePeer, "Stale iOS"), rssi = -65)

        // Advance 61 s: stalePeer's RPA MAC is now > 60 s old
        nowMs += 61_000L
        registry.onIdentityResolved("AA:00:00:00:00:02", PeerIdentity(backedOffPeer, "Failing Peer"), rssi = -62)
        registry.onIdentityResolved("AA:00:00:00:00:03", PeerIdentity(freshRelay, "Fresh Relay"), rssi = -55)

        val engine = RelayEngine(ownUserId = ownId, orgKeyStore = OrgKeyStore(), clockSec = { nowMs / 1000L })
        engine.originateMessage(dstUserId = stalePeer, text = "Relay me around stale MAC", needsReceipt = true)
        registry.onNewFrameQueued()

        val policy = OutboundRetryPolicy()
        policy.recordFailure(backedOffPeer, "AA:00:00:00:00:02", nowMs)

        val selected = policy.selectNudgeCandidates(
            peers = registry.snapshots(),
            activeAddresses = emptySet(),
            hasEligibleFrames = { engine.hasEligibleFramesFor(it) },
            canConnectForTransfer = { uid, hasWork -> registry.canConnectForTransfer(uid, hasWork) },
            maxConnections = 4,
            nowMs = nowMs,
        )
        // Stale RPA (>60s) AND backed-off peer skipped; healthy relay selected immediately
        assertEquals(listOf(freshRelay), selected.map { it.userId })

        // Even if only stalePeer exists, nextRetryDelayMs returns null (don't spin on dead RPA MAC)
        assertNull(
            policy.nextRetryDelayMs(
                peers = registry.snapshots().filter { it.userId == stalePeer },
                activeAddresses = emptySet(),
                hasEligibleFrames = { true },
                nowMs = nowMs,
            ),
        )
    }

    @Test
    fun overflowMissBacksOffTenMinutes() {
        val policy = OutboundRetryPolicy()
        val now = 1_000_000L
        val addr = "CC:00:00:00:00:01"

        assertEquals(10 * 60 * 1000L, policy.recordOverflowMiss(addr, now))
        assertTrue(policy.isAddressBackedOff(addr, now + 1))
        assertTrue(policy.isAddressBackedOff(addr, now + 599_999))
        assertFalse(policy.isAddressBackedOff(addr, now + 600_000))
    }

    @Test
    fun gattCacheRefreshAndErrorReasonClassification() {
        assertTrue(OutboundRetryPolicy.shouldRefreshGattCache("missing_linkup_chars"))
        assertTrue(OutboundRetryPolicy.shouldRefreshGattCache("discover_failed_133"))
        assertTrue(OutboundRetryPolicy.shouldRefreshGattCache("gatt_error_133"))
        assertFalse(OutboundRetryPolicy.shouldRefreshGattCache("drain_complete"))
        assertFalse(OutboundRetryPolicy.shouldRefreshGattCache("client_stopped"))

        assertTrue(OutboundRetryPolicy.isErrorDisconnectReason("gatt_error_133"))
        assertTrue(OutboundRetryPolicy.isErrorDisconnectReason("gatt_error_147"))
        assertTrue(OutboundRetryPolicy.isErrorDisconnectReason("gatt_error_19"))
        assertTrue(OutboundRetryPolicy.isErrorDisconnectReason("timeout"))
        assertTrue(OutboundRetryPolicy.isErrorDisconnectReason("write_failed_133"))
        assertFalse(OutboundRetryPolicy.isErrorDisconnectReason("drain_complete"))
        assertFalse(OutboundRetryPolicy.isErrorDisconnectReason("disconnected"))
        assertFalse(OutboundRetryPolicy.isErrorDisconnectReason("client_stopped"))
    }
}
