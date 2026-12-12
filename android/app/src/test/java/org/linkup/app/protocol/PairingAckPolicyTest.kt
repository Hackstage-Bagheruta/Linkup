package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * PAIR-ACK (`513d0bd2`): the responder-side urgent delivery policy.
 *
 * Acceptance rule from the task / iOS parity (`PairingAckDeliveryTests`):
 * - a `FRIEND_REQ` from an **unidentified** peer must be able to leave within <= 3 s, i.e. the unknown-peer
 *   backoff + identity throttle are bypassed and an identity connect may be attempted immediately;
 * - the bypass applies **only** while the window is open (negative control);
 * - the already-identified case still works and reports its delivery path.
 */
class PairingAckPolicyTest {

    private val peerHex = "b2b2b2b2b2b2b2b2"
    private val ackMsgIdHex = "0102030405060708"
    private val addr = "AA:BB:CC:DD:EE:FF"

    private class Clock(var now: Long = 1_000_000L) {
        fun advance(ms: Long) {
            now += ms
        }
    }

    // MARK: - 1. Acceptance: REQ from an unidentified peer -> ACK can leave within <= 3 s

    @Test
    fun ackFromUnidentifiedPeerCanLeaveWithinThreeSeconds() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })

        // Before any FRIEND_REQ the ordinary gates apply: nothing is urgent, so no bypass.
        assertFalse(policy.hasUrgentDelivery())
        assertFalse(policy.shouldBypassUnknownPeerGate())

        val queued = policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)
        assertEquals(ackMsgIdHex, queued.msgIdHex)
        assertFalse("had_identified_link must be false for the failing case", queued.hadIdentifiedLink)
        assertEquals(ackMsgIdHex, policy.pending(peerHex)?.msgIdHex)

        // At the instant the REQ arrives: the scan path may start an identity connect right away.
        assertTrue(policy.hasUrgentDelivery())
        assertTrue(policy.shouldBypassUnknownPeerGate())
        assertTrue("first identity connect must be allowed immediately", policy.tryAcquireUrgentIdentityConnect(addr))

        // … and 3 s later the window is still open, so a peer that only advertises then still gets connected
        // inside the ACK's 30 s TTL (the field failure was the 3/6/12 s backoff outliving it).
        clock.advance(3_000L)
        assertTrue(policy.isUrgent(peerHex))
        assertTrue(policy.shouldBypassUnknownPeerGate())
        assertTrue(policy.tryAcquireUrgentIdentityConnect(addr))
        assertEquals(PairingAckPolicy.URGENT_WINDOW_MS - 3_000L, policy.remainingMs(peerHex))

        // The window is the ACK TTL from BleSpec, i.e. 30 s (LOG-v1 pairing_ack_queued `window_s`).
        assertEquals(30_000L, PairingAckPolicy.URGENT_WINDOW_MS)
    }

    // MARK: - 2. Negative control: the bypass exists only while urgent

    @Test
    fun bypassAppliesOnlyWhileUrgent() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })

        // No REQ yet: the urgent gate is closed and the ordinary backoff/throttle is what runs.
        assertFalse("no REQ -> no bypass", policy.shouldBypassUnknownPeerGate())
        assertFalse(policy.isUrgent(peerHex))
        assertTrue(policy.urgentPeers().isEmpty())

        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)
        assertTrue(policy.shouldBypassUnknownPeerGate())

        // One second before the deadline the bypass is still on; one millisecond past it, off.
        clock.advance(PairingAckPolicy.URGENT_WINDOW_MS - 1)
        assertTrue(policy.shouldBypassUnknownPeerGate())
        clock.advance(1L)
        assertFalse("window elapsed -> back to the normal gates", policy.shouldBypassUnknownPeerGate())
        assertFalse(policy.isUrgent(peerHex))
        assertEquals(0L, policy.remainingMs(peerHex))
    }

    @Test
    fun urgentIdentityConnectIsRateLimitedToOncePerSecondPerAddressAndGlobally() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)

        assertTrue(policy.tryAcquireUrgentIdentityConnect(addr))
        // Same address inside the interval: refused (no GATT 133 tight loop).
        clock.advance(500L)
        assertFalse(policy.tryAcquireUrgentIdentityConnect(addr))
        // A different address inside the same interval: also refused, the urgent rate limit is global.
        assertFalse(policy.tryAcquireUrgentIdentityConnect("11:22:33:44:55:66"))
        // Interval elapsed: the address is allowed again …
        clock.advance(500L)
        assertTrue(policy.tryAcquireUrgentIdentityConnect(addr))
        // … but the global limiter still holds for the same millisecond, so a second address waits too.
        assertFalse(policy.tryAcquireUrgentIdentityConnect("11:22:33:44:55:66"))
        clock.advance(PairingAckPolicy.URGENT_RETRY_INTERVAL_MS)
        assertTrue(policy.tryAcquireUrgentIdentityConnect("11:22:33:44:55:66"))
    }

    // MARK: - 3. The identified case (the path that worked in the field)

    @Test
    fun identifiedPeerCaseReportsPathAndFreeSlots() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })

        val queued = policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = true)
        assertTrue("identified link -> ordinary nudge drains it", queued.hadIdentifiedLink)
        assertEquals(0L, policy.remainingMs(peerHex) - PairingAckPolicy.URGENT_WINDOW_MS)

        clock.advance(1_500L)
        val delivery = policy.noteDelivered(peerHex, ackMsgIdHex)
        assertEquals(PairingAckPolicy.PATH_IDENTITY_CONNECT, delivery?.path)
        assertEquals("identity-connect", delivery?.path)
        assertTrue(delivery!!.hadIdentifiedLink)
        assertEquals(1_500L, delivery.msSinceReq)

        // Delivery closes the window and forgets the frame; a second write ack must not double-log.
        assertFalse(policy.hasUrgentDelivery())
        assertNull(policy.pending(peerHex))
        assertNull(policy.noteDelivered(peerHex, ackMsgIdHex))

        // DeliveryContext: counters only, free_slots clamped at 0 (SPEC.md §3.3 cap is 4).
        val ctx = PairingAckPolicy.DeliveryContext(
            hasIdentifiedLink = true,
            isTransportRunning = true,
            isBackgroundScanMode = false,
            activeSessions = 3,
        )
        assertEquals(1L, ctx.freeSlots.toLong())
        val full = PairingAckPolicy.DeliveryContext(
            hasIdentifiedLink = false,
            isTransportRunning = false,
            isBackgroundScanMode = false,
            activeSessions = BleSpec.MAX_OUTBOUND_CONNECTIONS,
        )
        assertEquals("saturated connection budget -> no free slot", 0L, full.freeSlots.toLong())
    }

    // MARK: - 4. RECEIPT window (FRIEND_CONFIRM) and housekeeping

    @Test
    fun receiptWindowOpensWithoutTrackingAnAck() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })

        // SPEC.md §7.4: the initiator keeps the friend only when it receives the RECEIPT, same one-shot problem.
        policy.startWindow(peerHex)
        assertTrue(policy.isUrgent(peerHex))
        assertTrue(policy.shouldBypassUnknownPeerGate())
        assertNull("only FRIEND_ACK is tracked for pairing_ack_tx_path", policy.pending(peerHex))
        assertNull(policy.noteDelivered(peerHex, ackMsgIdHex))

        // A later FRIEND_CONFIRM refreshes the same window rather than shortening it.
        clock.advance(20_000L)
        policy.startWindow(peerHex)
        assertEquals(PairingAckPolicy.URGENT_WINDOW_MS, policy.remainingMs(peerHex))

        policy.clear(peerHex)
        assertFalse(policy.isUrgent(peerHex))
        assertFalse(policy.hasUrgentDelivery())
    }

    @Test
    fun mismatchedMsgIdDoesNotClaimTheWindow() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)

        // A relayed/other FRIEND_ACK for the same peer must not close our window.
        assertNull(policy.noteDelivered(peerHex, "ffffffffffffffff"))
        assertTrue(policy.hasUrgentDelivery())
        assertEquals(ackMsgIdHex, policy.pending(peerHex)?.msgIdHex)
    }

    @Test
    fun clearAllResetsWindowsAndRateLimit() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)
        policy.noteAckQueued("c3c3c3c3c3c3c3c3", "0a0b0c0d0e0f1011", hadIdentifiedLink = false)
        assertEquals(2, policy.urgentPeers().size)
        assertTrue(policy.tryAcquireUrgentIdentityConnect(addr))

        policy.clearAll()
        assertFalse(policy.hasUrgentDelivery())
        assertTrue(policy.urgentPeers().isEmpty())
        assertNull(policy.pending(peerHex))
        // The urgent rate limit is dropped too, so a later pairing does not inherit a stale slot.
        assertTrue(policy.tryAcquireUrgentIdentityConnect(addr))
    }

    // MARK: - 5. Scan-path acceptance (IdentityConnectGate = LinkUpGattClient.handleScanResult policy)

    @Test
    fun scanPathConnectsToUnidentifiedPeerWhileAckIsUrgent() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)

        // The field failure: the initiator's MAC is inside its 12 s unknown-peer backoff and the identity
        // throttle would also refuse. Urgent mode must bypass both so the ACK leaves within <= 3 s.
        var throttleConsulted = false
        val outcome = IdentityConnectGate.decide(
            urgentPairing = policy.shouldBypassUnknownPeerGate(),
            isAddressBackedOff = true,
            acquireUrgent = {
                clock.advance(3_000L)
                policy.tryAcquireUrgentIdentityConnect(addr)
            },
            acquireIdentityThrottle = {
                throttleConsulted = true
                false
            },
        )
        assertEquals(IdentityConnectGate.Outcome.CONNECT, outcome)
        assertFalse("the identity throttle must not gate an urgent pairing connect", throttleConsulted)
    }

    @Test
    fun scanPathKeepsOrdinaryGatesWhenNothingIsUrgent() {
        // Negative control: with no FRIEND_REQ/RECEIPT window the pre-fix policy is untouched.
        var throttleConsulted = false
        assertEquals(
            IdentityConnectGate.Outcome.SKIP_BACKOFF,
            IdentityConnectGate.decide(
                urgentPairing = false,
                isAddressBackedOff = true,
                acquireUrgent = { true },
                acquireIdentityThrottle = {
                    throttleConsulted = true
                    true
                },
            ),
        )
        assertFalse(throttleConsulted)
        assertEquals(
            IdentityConnectGate.Outcome.SKIP_THROTTLE,
            IdentityConnectGate.decide(
                urgentPairing = false,
                isAddressBackedOff = false,
                acquireUrgent = { true },
                acquireIdentityThrottle = { false },
            ),
        )
        assertEquals(
            IdentityConnectGate.Outcome.CONNECT,
            IdentityConnectGate.decide(
                urgentPairing = false,
                isAddressBackedOff = false,
                acquireUrgent = { false },
                acquireIdentityThrottle = { true },
            ),
        )
    }

    @Test
    fun urgentModeStillRateLimitsInsteadOfConnectingTwice() {
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = false)

        val first = IdentityConnectGate.decide(
            urgentPairing = true,
            isAddressBackedOff = false,
            acquireUrgent = { policy.tryAcquireUrgentIdentityConnect(addr) },
            acquireIdentityThrottle = { true },
        )
        val second = IdentityConnectGate.decide(
            urgentPairing = true,
            isAddressBackedOff = false,
            acquireUrgent = { policy.tryAcquireUrgentIdentityConnect(addr) },
            acquireIdentityThrottle = { true },
        )
        assertEquals(IdentityConnectGate.Outcome.CONNECT, first)
        assertEquals("urgent connects stay rate limited to 1/s per address", IdentityConnectGate.Outcome.SKIP_URGENT_RATE, second)
    }

    @Test
    fun identifiedPeerNeedsNoUrgentWindow() {
        // The case that worked in the field: an identified peripheral exists, the ordinary nudge drains the
        // ACK over the known-peer path and the gate is clear without any urgency.
        val clock = Clock()
        val policy = PairingAckPolicy(nowMs = { clock.now })
        val queued = policy.noteAckQueued(peerHex, ackMsgIdHex, hadIdentifiedLink = true)
        assertTrue(queued.hadIdentifiedLink)
        assertEquals(
            IdentityConnectGate.Outcome.CONNECT,
            IdentityConnectGate.decide(
                urgentPairing = false,
                isAddressBackedOff = false,
                acquireUrgent = { false },
                acquireIdentityThrottle = { true },
            ),
        )
        clock.advance(800L)
        assertEquals(PairingAckPolicy.PATH_IDENTITY_CONNECT, policy.noteDelivered(peerHex, ackMsgIdHex)?.path)
    }

    // MARK: - 6. LOG-v1 detail contract (same key names as iOS)

    @Test
    fun logEventNamesMatchIos() {
        assertEquals("pairing_ack_queued", PairingAckPolicy.EVENT_ACK_QUEUED)
        assertEquals("pairing_ack_tx_path", PairingAckPolicy.EVENT_ACK_TX_PATH)
        assertEquals("identity-connect", PairingAckPolicy.PATH_IDENTITY_CONNECT)
        assertEquals("same-link", PairingAckPolicy.PATH_SAME_LINK)
        assertEquals("pull", PairingAckPolicy.PATH_PULL)
    }
}
