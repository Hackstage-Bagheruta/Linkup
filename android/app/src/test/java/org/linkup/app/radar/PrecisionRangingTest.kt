package org.linkup.app.radar

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PrecisionRangingTest {
    private val friend = PrecisionPeer("paired-fingerprint", PrecisionMode.AndroidJetpackProvisioned)
    private val channel = UwbChannel(9, 10)
    private val role = UwbRole.Controller
    private val sample = PrecisionSample(2f, null, 0)
    private val authorized = AuthorizedUwbSession(
        friend, role, byteArrayOf(3, 4), channel, 123, ByteArray(16) { 42 }, Long.MAX_VALUE,
    )

    @Test
    fun disabledMissingExchangeUnsupportedAndDeniedStayOnBle() = runTest {
        val radio = FakeRadio(flowOf(sample))
        val updates = mutableListOf<PrecisionSample?>()
        val exchange = exchange { error("Permission gate must run before exchange") }
        val foreground = flowOf(true)
        val clock = { 0L }

        val disabled = PrecisionRanging(radio, clock)
        assertFalse(disabled.canRequestPermission(friend))
        disabled.run(friend, role, foreground, updates::add)
        PrecisionRanging(radio, clock, true).run(friend, role, foreground, updates::add)

        val enabled = PrecisionRanging(radio, clock, true, exchange)
        radio.supported = false
        assertFalse(enabled.canRequestPermission(friend))
        enabled.run(friend, role, foreground, updates::add)

        radio.supported = true
        radio.granted = false
        assertTrue(enabled.canRequestPermission(friend))
        enabled.run(friend, role, foreground, updates::add)
        assertEquals(0, radio.opens)
        assertEquals(listOf(null, null, null, null), updates)
    }

    @Test
    fun unavailableRadioDoesNotNegotiateAndUnboundSessionDoesNotRange() = runTest {
        val radio = FakeRadio(flowOf(sample))
        val updates = mutableListOf<PrecisionSample?>()
        val ranging = PrecisionRanging(radio, { 0L }, true, exchange {
            check(radio.available)
            AuthorizedUwbSession(
                friend.copy(pairedIdentity = "different-peer"), role,
                byteArrayOf(3, 4), channel, 123, ByteArray(16), Long.MAX_VALUE,
            )
        })
        radio.available = false
        ranging.run(friend, role, flowOf(true), updates::add)
        radio.available = true
        ranging.run(friend, role, flowOf(true), updates::add)
        assertEquals(2, radio.opens)
        assertEquals(0, radio.ranges)
        assertTrue(updates.all { it == null })
    }

    @Test
    fun disconnectClearsPrecisionAndDiscardsSessionKey() = runTest {
        val radio = FakeRadio(flow {
            emit(sample)
            throw IllegalStateException("Ranging service disconnected")
        })
        val updates = mutableListOf<PrecisionSample?>()
        val ranging = PrecisionRanging(radio, { 0L }, true, exchange { authorized })
        ranging.run(friend, role, flowOf(true), updates::add)
        assertEquals(listOf(null, sample, null), updates)
        assertTrue(authorized.sessionKey.all { it == 0.toByte() })
    }

    @Test
    fun freshnessTimeoutRestoresBleAndBackgroundStopsTheSession() = runTest {
        val foreground = MutableStateFlow(true)
        var stopped = false
        val radio = FakeRadio(flow {
            try {
                emit(sample)
                awaitCancellation()
            } finally {
                stopped = true
            }
        })
        val updates = mutableListOf<PrecisionSample?>()
        val ranging = PrecisionRanging(
            radio, { testScheduler.currentTime * 1_000_000L }, true, exchange { authorized },
        )
        val radar = launch { ranging.run(friend, role, foreground, updates::add) }
        runCurrent()
        assertEquals(sample, updates.last())
        advanceTimeBy(2_000)
        runCurrent()
        assertNull(updates.last())
        assertFalse(stopped)

        foreground.value = false
        runCurrent()
        assertTrue(stopped)
        foreground.value = true
        runCurrent()
        assertEquals(1, radio.ranges)
        radar.cancel()
    }

    @Test
    fun missingConsentLeavesBleAndDoesNotStartRadioSession() = runTest {
        val radio = FakeRadio(flowOf(sample))
        val updates = mutableListOf<PrecisionSample?>()
        val ranging = PrecisionRanging(radio, { 0L }, true, exchange { null })
        ranging.run(friend, role, flowOf(true), updates::add)
        assertEquals(0, radio.ranges)
        assertTrue(updates.all { it == null })
    }

    private fun exchange(find: () -> AuthorizedUwbSession?) = object : AuthenticatedUwbExchange {
        override suspend fun exchange(peer: PrecisionPeer, role: UwbRole, offer: UwbOffer) = find()
    }

    private inner class FakeRadio(private val samples: Flow<PrecisionSample>) : AndroidPrecisionRadio {
        var supported = true
        var granted = true
        var available = true
        var opens = 0
        var ranges = 0

        override fun supportsProvisionedUwb() = supported
        override fun hasPermission() = granted

        override suspend fun open(role: UwbRole): OpenPrecisionRadio? {
            opens++
            if (!available) return null
            return object : OpenPrecisionRadio {
                override val offer = UwbOffer(byteArrayOf(1, 2), channel)
                override fun range(session: AuthorizedUwbSession): Flow<PrecisionSample> {
                    ranges++
                    return samples
                }
            }
        }
    }
}
