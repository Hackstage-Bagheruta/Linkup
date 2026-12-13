package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.RelayPolicy

/**
 * TE-1 Android (5f32076a) §4.5 connection ranking, §4.6 identity-read throttle, and 60 s LinkUp
 * density window pruning at snapshot time. 1:1 port of iOS `ConnectionRankingTests.swift` plus
 * throttle & density-window checks (`c850afe` parity).
 */
class ConnectionRankingTest {

    private fun peerId(n: Int): Bytes8 = Bytes8(
        byteArrayOf((0xB0 + n).toByte(), 1, 2, 3, 4, 5, 6, 7)
    )

    private fun addr(n: Int): String = String.format("AA:BB:CC:DD:EE:%02X", n)

    private fun candidate(
        n: Int,
        rssi: Int,
        eligibleCount: Int = 1,
        hasDirectFrame: Boolean = false,
    ): RankedPeerCandidate = RankedPeerCandidate(
        userId = peerId(n),
        address = addr(n),
        eligibleCount = eligibleCount,
        hasDirectFrame = hasDirectFrame,
        rssi = rssi,
    )

    /**
     * Lightweight deterministic harness mirroring `LinkUpGattClient`'s active-session tracking
     * around [RelayConnectionController].
     */
    private class Harness(policy: RelayPolicy) {
        val controller = RelayConnectionController(policy)
        private val activeAddresses = LinkedHashSet<String>()
        private val explorationAddresses = LinkedHashSet<String>()
        private val connectedOrder = ArrayList<Int>()
        private val candidatesByN = LinkedHashMap<Int, RankedPeerCandidate>()

        fun register(vararg peers: RankedPeerCandidate) {
            for ((idx, c) in peers.withIndex()) {
                val n = (c.userId.bytes[0].toInt() and 0xFF) - 0xB0
                candidatesByN[if (n > 0) n else idx + 1] = c
            }
        }

        fun tryConnect(n: Int) {
            val c = candidatesByN[n] ?: return
            if (activeAddresses.contains(c.address)) return
            when (
                controller.decideImmediateConnect(
                    candidate = c,
                    activeSessionCount = activeAddresses.size,
                    activeExplorationCount = explorationAddresses.size,
                )
            ) {
                ConnectDecision.CONNECT_NORMAL -> {
                    activeAddresses.add(c.address)
                    connectedOrder.add(n)
                }
                ConnectDecision.CONNECT_EXPLORATION -> {
                    activeAddresses.add(c.address)
                    explorationAddresses.add(c.address)
                    connectedOrder.add(n)
                }
                ConnectDecision.DEFER_TO_RANKED_PASS, ConnectDecision.SKIP -> Unit
            }
        }

        fun runRankedPass() {
            val selected = controller.selectRankedPassCandidates(
                candidates = candidatesByN.values.toList(),
                activeAddresses = activeAddresses,
            )
            for (c in selected) {
                val n = (c.userId.bytes[0].toInt() and 0xFF) - 0xB0
                activeAddresses.add(c.address)
                connectedOrder.add(n)
            }
        }

        fun connected(): List<Int> = connectedOrder.toList()
        fun activeSessionCount(): Int = activeAddresses.size
        fun explorationSessionCount(): Int = explorationAddresses.size
    }

    @Test
    fun lastSlotGoesToTheBestRankedPeer() {
        val h = Harness(RelayPolicy.TE1)
        h.register(
            candidate(1, rssi = -60, eligibleCount = 1),
            candidate(2, rssi = -60, eligibleCount = 1),
            candidate(3, rssi = -60, eligibleCount = 1),
            candidate(4, rssi = -50, eligibleCount = 1),
            candidate(5, rssi = -70, eligibleCount = 3),
            candidate(6, rssi = -80, eligibleCount = 2, hasDirectFrame = true),
        )
        for (n in 1..4) h.tryConnect(n)
        assertEquals(
            "the last slot is not given to the first advert (peer 4)",
            listOf(1, 2, 3),
            h.connected(),
        )

        h.runRankedPass()
        assertEquals(
            "dst first, ahead of more frames (5) or stronger RSSI (4)",
            listOf(1, 2, 3, 6),
            h.connected(),
        )
        assertEquals(4, h.activeSessionCount())
    }

    @Test
    fun rankedPassOrdersByFrameCountThenRssi() {
        val h = Harness(RelayPolicy.TE1)
        h.register(
            candidate(1, rssi = -60, eligibleCount = 1),
            candidate(2, rssi = -60, eligibleCount = 1),
            candidate(3, rssi = -50, eligibleCount = 1),
            candidate(4, rssi = -75, eligibleCount = 4),
            candidate(5, rssi = -55, eligibleCount = 1),
        )
        h.tryConnect(1)
        h.tryConnect(2)
        h.runRankedPass()
        assertEquals(
            "4 has the most frames, then 3 has the strongest RSSI",
            listOf(1, 2, 4, 3),
            h.connected(),
        )
    }

    @Test
    fun belowFloorPeersOnlyUseTheExplorationSlot() {
        val h = Harness(RelayPolicy.TE1)
        h.register(
            candidate(1, rssi = -95, eligibleCount = 1),
            candidate(2, rssi = -92, eligibleCount = 1),
            candidate(3, rssi = -99, eligibleCount = 1, hasDirectFrame = true),
        )
        h.tryConnect(1)
        h.tryConnect(2)
        h.tryConnect(3)
        assertEquals(
            "one exploration slot; a dst peer ignores the floor",
            listOf(1, 3),
            h.connected(),
        )
        assertEquals(1, h.explorationSessionCount())
    }

    @Test
    fun baselineConnectsInAdvertOrder() {
        val h = Harness(RelayPolicy.BASELINE)
        h.register(
            candidate(1, rssi = -95, eligibleCount = 1),
            candidate(2, rssi = -60, eligibleCount = 1),
            candidate(3, rssi = -60, eligibleCount = 1),
            candidate(4, rssi = -60, eligibleCount = 1),
            candidate(5, rssi = -60, eligibleCount = 1, hasDirectFrame = true),
        )
        for (n in 1..5) h.tryConnect(n)
        h.runRankedPass()
        assertEquals(
            "baseline: first four adverts, no floor, no ranking",
            listOf(1, 2, 3, 4),
            h.connected(),
        )
    }

    @Test
    fun identityThrottleOffByDefaultAndActiveWhenEnabled() {
        val t0 = 1_000_000L

        // Default TE-1 preset (`te1_l2_nothrottle`): identity throttle is OFF even at high density.
        val defaultCtrl = RelayConnectionController(RelayPolicy.TE1)
        for (i in 0 until 35) {
            defaultCtrl.recordLinkUpAdvert("peer-$i", t0)
        }
        assertTrue(defaultCtrl.tryAcquireIdentityConnect(t0))
        assertTrue(defaultCtrl.tryAcquireIdentityConnect(t0 + 100L))
        assertTrue(defaultCtrl.tryAcquireIdentityConnect(t0 + 200L))

        // With identity throttle enabled (`te1_l2`): throttled at density >= 30 within 2.5 s.
        val throttledPolicy = RelayPolicy.fromFlags(enabled = true, identityThrottleEnabled = true)
        val throttledCtrl = RelayConnectionController(throttledPolicy)
        for (i in 0 until 29) {
            throttledCtrl.recordLinkUpAdvert("peer-$i", t0)
        }
        // Below density threshold (29 < 30): not throttled.
        assertTrue(throttledCtrl.tryAcquireIdentityConnect(t0))
        assertTrue(throttledCtrl.tryAcquireIdentityConnect(t0 + 100L))

        // At density 30: throttled within 2500 ms, allowed once >= 2500 ms elapses.
        throttledCtrl.recordLinkUpAdvert("peer-29", t0 + 100L)
        assertFalse(throttledCtrl.tryAcquireIdentityConnect(t0 + 1_000L))
        assertFalse(throttledCtrl.tryAcquireIdentityConnect(t0 + 2_599L))
        assertTrue(throttledCtrl.tryAcquireIdentityConnect(t0 + 2_600L))
    }

    @Test
    fun densityWindowPrunesAtSnapshotTime() {
        val ctrl = RelayConnectionController(RelayPolicy.TE1)
        val t0 = 100_000L
        ctrl.recordLinkUpAdvert("p1", t0)
        ctrl.recordLinkUpAdvert("p2", t0 + 20_000L)
        ctrl.recordLinkUpAdvert("p3", t0 + 50_000L)

        // At t0 + 55 s: all 3 are within the 60 s window.
        assertEquals(3, ctrl.countersSnapshot(t0 + 55_000L).density)

        // At t0 + 61 s: p1 is > 60 s old and pruned at snapshot time even with no new advert.
        assertEquals(2, ctrl.countersSnapshot(t0 + 61_000L).density)

        // At t0 + 81 s: p1 and p2 are > 60 s old; only p3 remains.
        assertEquals(1, ctrl.countersSnapshot(t0 + 81_000L).density)

        // At t0 + 111 s: all entries expired -> density is 0.
        assertEquals(0, ctrl.countersSnapshot(t0 + 111_000L).density)
    }
}
