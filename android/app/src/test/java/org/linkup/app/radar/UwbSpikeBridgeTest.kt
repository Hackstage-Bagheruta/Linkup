package org.linkup.app.radar

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UWB-SPIKE-BRIDGE (task 70c69146) JVM proof.
 *
 * These tests cover everything the field spike depends on that a phone is not needed for: the token
 * codec, the symmetric role/session derivation, every refusal path (no token, own token, channel,
 * preamble), and the rule that the screen never invents a direction. The hardware half - an actual
 * ranging session on two UWB phones - cannot be run here and is not claimed.
 */
class UwbSpikeBridgeTest {
    private val classroom = byteArrayOf(0x1A, 0x2B)
    private val other = byteArrayOf(0x7F, 0x01)

    private fun token(
        controller: ByteArray = classroom,
        controlee: ByteArray = classroom,
        channel: Int = 9,
        preamble: Int = 10,
        platform: UwbSpikePlatform = UwbSpikePlatform.Android,
    ) = UwbSpikeToken(platform, controller, controlee, channel, preamble)

    @Test
    fun tokenCodecRoundTripsEveryField() {
        val encoded = UwbSpikeTokenCodec.encode(token(channel = 6, preamble = 0, platform = UwbSpikePlatform.Ios))
        assertTrue(encoded.startsWith("linkup-uwb-spike:v1:"))
        val decoded = UwbSpikeTokenCodec.decode(encoded)
        assertNotNull(decoded)
        assertEquals(UwbSpikePlatform.Ios, decoded!!.platform)
        assertEquals("1a2b", decoded.controllerAddressHex)
        assertEquals("1a2b", decoded.controleeAddressHex)
        assertEquals(6, decoded.channel)
        assertEquals(0, decoded.preambleIndex)
        assertEquals(encoded, UwbSpikeTokenCodec.encode(decoded))
    }

    @Test
    fun tokenCodecToleratesSurroundingWhitespaceOnly() {
        val encoded = UwbSpikeTokenCodec.encode(token())
        assertEquals(encoded, UwbSpikeTokenCodec.encode(UwbSpikeTokenCodec.decode("  $encoded\n")!!))
    }

    @Test
    fun tokenCodecRefusesAnythingThatIsNotAWholeValidToken() {
        val good = UwbSpikeTokenCodec.encode(token())
        val broken = listOf(
            "",
            "hello",
            good.removePrefix("linkup-uwb-spike:v1:"),
            good.replace("v1", "v2"),
            good.replace("android", "blackberry"),
            // odd-length address hex
            good.replace("1a2b:1a2b", "1a2b:1a2"),
            // non-hex address
            good.replace("1a2b:1a2b", "1a2b:1a2z"),
            // empty address
            good.replace(":1a2b:1a2b:", ":1a2b::"),
            // channel outside the UWB channel set
            good.replace(":9:10", ":7:10"),
            // preamble outside 0..255
            good.replace(":9:10", ":9:300"),
            // an extra field
            "$good:9",
            // a missing field
            good.substringBeforeLast(":"),
        )
        for (candidate in broken) {
            assertNull("must refuse <$candidate>", UwbSpikeTokenCodec.decode(candidate))
        }
    }

    @Test
    fun rolesAndSessionAreSymmetricAcrossTheTwoPhones() {
        val low = token(controller = byteArrayOf(0x01, 0x02), controlee = byteArrayOf(0x11, 0x22))
        val high = token(controller = byteArrayOf(0x7F, 0x01), controlee = byteArrayOf(0x33, 0x44))
        val now = 1_000_000L

        val onHigh = UwbSpikePairing.resolve(high, low, now) as UwbSpikeResolution.Ready
        val onLow = UwbSpikePairing.resolve(low, high, now) as UwbSpikeResolution.Ready

        // Exactly one controller, and both phones agree on which one it is.
        assertEquals(UwbRole.Controller, onHigh.plan.role)
        assertEquals(UwbRole.Controlee, onLow.plan.role)
        // Same session id and key on both phones, because both derive them from the same two addresses.
        assertEquals(onHigh.plan.session.sessionId, onLow.plan.session.sessionId)
        assertArrayEquals(onHigh.plan.session.sessionKey, onLow.plan.session.sessionKey)
        assertEquals(16, onHigh.plan.session.sessionKey.size)
        // Each phone ranges against the address of the role its peer actually plays.
        assertArrayEquals(low.controleeAddress, onHigh.plan.session.peerAddress)
        assertArrayEquals(high.controllerAddress, onLow.plan.session.peerAddress)
        assertEquals(low.controleeAddressHex, onHigh.plan.session.peer.pairedIdentity)
        assertEquals(high.controllerAddressHex, onLow.plan.session.peer.pairedIdentity)
        // The session always carries the channel and preamble both tokens agreed on.
        assertEquals(9, onHigh.plan.session.channel.channel)
        assertEquals(10, onHigh.plan.session.channel.preambleIndex)
        assertEquals(now + UwbSpikePairing.SESSION_TTL_NANOS, onHigh.plan.session.expiresAtNanos)
    }

    @Test
    fun derivedSessionIdIsNeverTheStacksZeroValue() {
        val seen = mutableSetOf<Int>()
        for (a in 0..63) {
            val low = byteArrayOf(a.toByte(), 0x10)
            val high = byteArrayOf(0x40, a.toByte())
            val id = UwbSpikePairing.sessionIdFor(low, high)
            assertTrue("session id must not be 0 (pair a=$a)", id != 0)
            seen += id
        }
        assertEquals("64 distinct pairs must not collapse to one session id", 64, seen.size)
    }

    @Test
    fun addressOrderingIsLengthThenUnsignedValue() {
        assertEquals(0, UwbSpikePairing.compareAddresses(byteArrayOf(1, 2), byteArrayOf(1, 2)))
        assertTrue(UwbSpikePairing.compareAddresses(byteArrayOf(1, 2), byteArrayOf(1, 3)) < 0)
        assertTrue(UwbSpikePairing.compareAddresses(byteArrayOf(0x80.toByte()), byteArrayOf(0x7F)) > 0)
        assertTrue(UwbSpikePairing.compareAddresses(byteArrayOf(0x01), byteArrayOf(0x01, 0x00)) < 0)
    }

    @Test
    fun pairingRefusesMissingOwnChannelAndPreambleTokens() {
        val own = token(controller = byteArrayOf(0x01, 0x02), controlee = byteArrayOf(0x03, 0x04))

        assertEquals(
            UwbSpikeRefusal.MissingPeerToken,
            (UwbSpikePairing.resolve(own, null, 0L) as UwbSpikeResolution.Refused).reason,
        )
        assertEquals(
            UwbSpikeRefusal.SameAddress,
            (UwbSpikePairing.resolve(own, token(controller = byteArrayOf(0x01, 0x02)), 0L) as
                UwbSpikeResolution.Refused).reason,
        )
        assertEquals(
            UwbSpikeRefusal.ChannelMismatch,
            (UwbSpikePairing.resolve(
                own,
                token(controller = byteArrayOf(0x7F), channel = 5),
                0L,
            ) as UwbSpikeResolution.Refused).reason,
        )
        assertEquals(
            UwbSpikeRefusal.PreambleMismatch,
            (UwbSpikePairing.resolve(
                own,
                token(controller = byteArrayOf(0x7F), preamble = 11),
                0L,
            ) as UwbSpikeResolution.Refused).reason,
        )
        // A refusal always has copy a person can read, and it is never an error code.
        for (reason in UwbSpikeRefusal.entries) {
            val text = UwbSpikePresentation.refusalText(reason)
            assertTrue(text.isNotBlank())
            assertFalse(text.contains("Exception"))
        }
    }

    @Test
    fun exchangeOnlyHandsOverASessionForItsOwnRolePeerAndAddress() = runTest {
        val own = token(controller = byteArrayOf(0x01, 0x02), controlee = byteArrayOf(0x03, 0x04))
        val peer = token(controller = byteArrayOf(0x7F, 0x01), controlee = byteArrayOf(0x08, 0x09))
        val exchange = UwbSpikeExchange(own, peer) { 0L }
        val plan = (exchange.resolution as UwbSpikeResolution.Ready).plan
        val expectedPeer = plan.session.peer
        // The phone with the greater controller address is the controller.
        assertEquals(UwbRole.Controlee, plan.role)

        assertNull("wrong role", exchange.exchange(expectedPeer, UwbRole.Controller, UwbOffer(own.controllerAddress, plan.session.channel)))
        assertNull(
            "wrong peer",
            exchange.exchange(
                PrecisionPeer("not-the-peer", PrecisionMode.AndroidJetpackProvisioned),
                plan.role,
                UwbOffer(own.controleeAddress, plan.session.channel),
            ),
        )
        assertNull(
            "own address offered",
            exchange.exchange(expectedPeer, plan.role, UwbOffer(byteArrayOf(0x7F, 0x01), plan.session.channel)),
        )
        assertNull(
            "address size mismatch",
            exchange.exchange(expectedPeer, plan.role, UwbOffer(byteArrayOf(0x0F), plan.session.channel)),
        )
        val handed = exchange.exchange(expectedPeer, plan.role, UwbOffer(own.controleeAddress, plan.session.channel))
        assertNotNull(handed)
        assertEquals(plan.session.sessionId, handed!!.sessionId)
    }

    @Test
    fun exchangeStopsHandingOverTheSessionOnceTheTokenGoesStale() = runTest {
        var now = 0L
        val own = token(controller = byteArrayOf(0x01, 0x02), controlee = byteArrayOf(0x03, 0x04))
        val peer = token(controller = byteArrayOf(0x7F, 0x01), controlee = byteArrayOf(0x08, 0x09))
        val exchange = UwbSpikeExchange(own, peer) { now }
        val plan = (exchange.resolution as UwbSpikeResolution.Ready).plan
        val offer = UwbOffer(own.controllerAddress, plan.session.channel)

        assertNotNull(exchange.exchange(plan.session.peer, plan.role, offer))
        now = UwbSpikePairing.SESSION_TTL_NANOS
        assertNull("a token older than the TTL must not start a session", exchange.exchange(plan.session.peer, plan.role, offer))
    }

    @Test
    fun exchangeRefusesWhenThereIsNoPeerToken() = runTest {
        val own = token()
        val exchange = UwbSpikeExchange(own, null) { 0L }
        assertEquals(UwbSpikeRefusal.MissingPeerToken, (exchange.resolution as UwbSpikeResolution.Refused).reason)
        assertNull(
            exchange.exchange(
                PrecisionPeer("1a2b", PrecisionMode.AndroidJetpackProvisioned),
                UwbRole.Controller,
                UwbOffer(byteArrayOf(0x7F), UwbChannel(9, 10)),
            ),
        )
    }

    @Test
    fun gateReportsTheHonestCapabilityInsteadOfAnError() {
        assertEquals(
            UwbSpikeGate.DebugBuildRequired,
            UwbSpikeEntry.gate(debugBuild = false, sdkInt = 34, hasUwbFeature = true, hasPermission = true),
        )
        assertEquals(
            UwbSpikeGate.ApiTooOld,
            UwbSpikeEntry.gate(debugBuild = true, sdkInt = 33, hasUwbFeature = true, hasPermission = true),
        )
        // A non-UWB phone is a stated capability, not a failure: it keeps Bluetooth warmth.
        assertEquals(
            UwbSpikeGate.UwbRadioMissing,
            UwbSpikeEntry.gate(debugBuild = true, sdkInt = 34, hasUwbFeature = false, hasPermission = true),
        )
        assertEquals(
            UwbSpikeGate.PermissionMissing,
            UwbSpikeEntry.gate(debugBuild = true, sdkInt = 34, hasUwbFeature = true, hasPermission = false),
        )
        assertEquals(
            UwbSpikeGate.Available,
            UwbSpikeEntry.gate(debugBuild = true, sdkInt = 34, hasUwbFeature = true, hasPermission = true),
        )
        assertEquals("", UwbSpikeEntry.refusalText(UwbSpikeGate.Available))
        assertEquals(
            "This phone has no UWB radio, so distance and direction stay on Bluetooth warmth.",
            UwbSpikeEntry.refusalText(UwbSpikeGate.UwbRadioMissing),
        )
    }

    @Test
    fun readoutNeverInventsADirection() {
        // A cross-platform pair can never show an arrow, even if a number arrives.
        val crossPlatform = UwbSpikePresentation.readout(2f, 30f, UwbSpikePlatform.Ios)
        assertEquals(UwbSpikePresentation.DIRECTION_UNKNOWN, crossPlatform.directionText)
        assertNull(crossPlatform.arrowDegrees)
        assertEquals("~2.0 m", crossPlatform.distanceText)

        val noPeerYet = UwbSpikePresentation.readout(null, null, null)
        assertEquals(UwbSpikePresentation.DIRECTION_UNKNOWN, noPeerYet.directionText)
        assertEquals(UwbSpikePresentation.DISTANCE_UNKNOWN, noPeerYet.distanceText)
        assertNull(noPeerYet.arrowDegrees)

        val androidPair = UwbSpikePresentation.readout(12.4f, -30f, UwbSpikePlatform.Android)
        assertEquals("~12 m", androidPair.distanceText)
        assertEquals("arrow -30 deg", androidPair.directionText)
        assertEquals(-30f, androidPair.arrowDegrees)

        // A distance-only Android pair (no azimuth reported) stays honest too.
        val distanceOnly = UwbSpikePresentation.readout(3.25f, null, UwbSpikePlatform.Android)
        assertEquals(UwbSpikePresentation.DIRECTION_UNKNOWN, distanceOnly.directionText)
        assertNull(distanceOnly.arrowDegrees)

        // Nonsense from the stack never reaches the screen.
        val garbage = UwbSpikePresentation.readout(Float.NaN, 400f, UwbSpikePlatform.Android)
        assertEquals(UwbSpikePresentation.DISTANCE_UNKNOWN, garbage.distanceText)
        assertNull(garbage.arrowDegrees)
    }

    @Test
    fun lastTenMetresShowOneDecimal() {
        assertEquals("~0.4 m", UwbSpikePresentation.readout(0.44f, null, UwbSpikePlatform.Android).distanceText)
        assertEquals("~9.9 m", UwbSpikePresentation.readout(9.99f, null, UwbSpikePlatform.Android).distanceText)
        assertEquals("~10 m", UwbSpikePresentation.readout(10.4f, null, UwbSpikePlatform.Android).distanceText)
    }
}
