package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * RADAR-3 §4/§5: [LocationSharingEngine] around the SPEC v1.3 LOC AEAD.
 * Covers the wire round-trip, quantized coordinates, per-key replay, FLAG_STOP/FLAG_REQ
 * and the persisted sequence counter (a restart must not reuse or re-accept a seq).
 */
class LocationSharingEngineTest {
    private val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val privA = V13Crypto.generateX25519PrivateKey()
    private val privB = V13Crypto.generateX25519PrivateKey()
    private val pubA = V13Crypto.x25519PublicFromPrivate(privA)
    private val pubB = V13Crypto.x25519PublicFromPrivate(privB)
    private val now = 1_797_070_000L

    @Test
    fun coordinateFrameRoundTripsAndIsQuantized() {
        val a = LocationSharingEngine(aId, privA)
        val b = LocationSharingEngine(bId, privB)

        val frame = a.makeFrame(
            peerId = bId,
            peerX25519Pub32 = pubB,
            nowSec = now,
            locFlags = Radar3.FLAG_REQ,
            lat = 43.96585,
            lon = 28.64305,
            accuracyM = 4.25,
        )
        assertNotNull(frame)
        assertEquals(FrameType.LOC, frame!!.type)
        assertEquals(0, frame.maxHops)
        assertEquals(aId, frame.srcId)
        assertEquals(bId, frame.dstId)

        val outcome = b.handleIncoming(frame, pubA, now)
        assertTrue(outcome is LocationSharingEngine.ReceiveOutcome.Accepted)
        val p = (outcome as LocationSharingEngine.ReceiveOutcome.Accepted).plaintext
        assertEquals(439_658_500, p.latE7)
        assertEquals(286_430_500, p.lonE7)
        assertEquals(43, p.accuracyDm)
        assertEquals(1L, p.seq)
        assertTrue(p.isRequest)
        assertEquals(1, a.locTxCount)
        assertEquals(1, b.locRxCount)

        val entry = b.entry(aId)
        assertNotNull(entry)
        assertEquals(43.96585, entry!!.fix!!.lat, 1e-9)
        assertEquals(28.64305, entry.fix!!.lon, 1e-9)
        assertEquals(4.3, entry.fix!!.accuracyM, 1e-9)
        assertEquals(now + Radar3.REQ_WINDOW_SEC, entry.reqUntil)
    }

    @Test
    fun replayedSeqIsDroppedAndStopRevokesTheFix() {
        val a = LocationSharingEngine(aId, privA)
        val b = LocationSharingEngine(bId, privB)

        val first = a.makeFrame(bId, pubB, now, 0, 43.96585, 28.64305, 5.0)!!
        assertTrue(b.handleIncoming(first, pubA, now) is LocationSharingEngine.ReceiveOutcome.Accepted)
        // Exact same frame again (same seq): replay must be dropped.
        assertTrue(b.handleIncoming(first, pubA, now) is LocationSharingEngine.ReceiveOutcome.Dropped)
        assertEquals(1, b.locDropCount)

        val stop = a.makeStopFrame(bId, pubB, now + 1)!!
        assertTrue(b.handleIncoming(stop, pubA, now + 1) is LocationSharingEngine.ReceiveOutcome.Accepted)
        assertNull("FLAG_STOP erases the cached fix", b.entry(aId)?.fix)
    }

    @Test
    fun persistedSequenceRejectsOldFrameAfterRestart() {
        val store = LocationSharingEngine.InMemorySequenceStore()
        val a1 = LocationSharingEngine(aId, privA, store)
        val b1 = LocationSharingEngine(bId, privB, store)
        val frame1 = a1.makeFrame(bId, pubB, now, 0, 43.96585, 28.64305, 5.0)!!
        assertTrue(b1.handleIncoming(frame1, pubA, now) is LocationSharingEngine.ReceiveOutcome.Accepted)

        // "Restart": new engine instances, same persisted seq store.
        val a2 = LocationSharingEngine(aId, privA, store)
        val b2 = LocationSharingEngine(bId, privB, store)
        assertTrue(
            "old frame must still be a replay after restart",
            b2.handleIncoming(frame1, pubA, now + 5) is LocationSharingEngine.ReceiveOutcome.Dropped,
        )
        val frame2 = a2.makeFrame(bId, pubB, now + 30, 0, 43.96585, 28.64305, 5.0)!!
        val ok = b2.handleIncoming(frame2, pubA, now + 30)
        assertTrue(ok is LocationSharingEngine.ReceiveOutcome.Accepted)
        assertEquals(2L, (ok as LocationSharingEngine.ReceiveOutcome.Accepted).plaintext.seq)
    }

    @Test
    fun noKeyMeansNoFrame() {
        val a = LocationSharingEngine(aId, V13Crypto.generateX25519PrivateKey())
        assertNull(a.makeFrame(bId, ByteArray(32), now, 0, 1.0, 2.0, 5.0))
    }

    @Test
    fun noFixRequestCarriesNoCoordinates() {
        val a = LocationSharingEngine(aId, privA)
        val b = LocationSharingEngine(bId, privB)

        val frame = a.makeFrame(bId, pubB, now, Radar3.FLAG_REQ or Radar3.FLAG_NOFIX)!!
        val outcome = b.handleIncoming(frame, pubA, now)
        assertTrue(outcome is LocationSharingEngine.ReceiveOutcome.Accepted)
        val p = (outcome as LocationSharingEngine.ReceiveOutcome.Accepted).plaintext
        assertTrue(p.isRequest)
        assertTrue(p.isNoFix)
        assertEquals(0, p.latE7)
        assertEquals(0, p.lonE7)
        assertEquals(0, p.accuracyDm)
        assertNull(b.entry(aId)?.fix)
    }
}
