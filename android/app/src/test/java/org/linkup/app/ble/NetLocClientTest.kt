package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.LocationSharingEngine
import org.linkup.app.protocol.NetLocProtocol
import org.linkup.app.protocol.Radar3
import org.linkup.app.protocol.V13Crypto

class NetLocClientTest {

    @Test
    fun requiresHttpsUrlAndRejectsHttp() {
        val defaultClient = NetLocClient()
        assertFalse(defaultClient.isEnabled())

        val httpClient = NetLocClient(NetLocConfig(enabled = true, baseUrl = "http://127.0.0.1:8080"))
        assertFalse(httpClient.isEnabled())
        assertNull(httpClient.getMailbox("/loc/${"0".repeat(32)}"))

        val httpsClient = NetLocClient(NetLocConfig(enabled = true, baseUrl = "https://linkup.example"))
        assertTrue(httpsClient.isEnabled())
    }

    @Test
    fun dedupesLastFourMidsAndSharesBleNetReplayCounters() {
        val aPriv = V13Crypto.generateX25519PrivateKey()
        val aPub = V13Crypto.x25519PublicFromPrivate(aPriv)
        val bPriv = V13Crypto.generateX25519PrivateKey()
        val bPub = V13Crypto.x25519PublicFromPrivate(bPriv)

        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")

        val engineA = LocationSharingEngine(aId, aPriv)
        val engineB = LocationSharingEngine(bId, bPriv)
        val clientB = NetLocClient(NetLocConfig(enabled = true, baseUrl = "https://linkup.example"))

        val nowSec = 1_700_000_000L

        // Shared TX counter: BLE seq=1, then NET seq=2
        val bleFrame1 = requireNotNull(
            engineA.makeFrame(bId, bPub, nowSec, Radar3.FLAG_REQ, 43.96585, 28.64305, 5.0),
        )
        val netReq2 = requireNotNull(
            engineA.makeNetPutRequest(bId, bPub, nowSec + 5, NetLocProtocol.FLAG_REQ, 43.96590, 28.64310, 5.0),
        )

        // Receiver B accepts BLE seq=1 -> NET seq=1 must be rejected as replay
        assertTrue(engineB.handleIncoming(bleFrame1, aPub, nowSec + 1) is LocationSharingEngine.ReceiveOutcome.Accepted)

        val locKeyAB = requireNotNull(V13Crypto.deriveLocKey(aPriv, bPub, aId, bId)).key32
        val sharedAB = requireNotNull(V13Crypto.x25519SharedSecret(aPriv, bPub))
        val mboxAB = NetLocProtocol.deriveMailboxKey(sharedAB, aId, bId)
        val replayNet1 = NetLocProtocol.sealNet(
            locKey32 = locKeyAB,
            mailboxKey32 = mboxAB,
            msgId = Bytes8.fromHex("0101010101010101"),
            createdAtSec = nowSec + 2,
            srcId = aId,
            dstId = bId,
            fields = NetLocProtocol.LocFields(439658500, 286430500, 50, seq = 1L, flags = 0),
        )
        assertNull(clientB.processFetchedBody(engineB, aId, aPub, replayNet1.body.toJsonObject(), nowSec + 3))

        // Receiver B accepts NET seq=2
        val body2 = netReq2.body.toJsonObject()
        val state2 = clientB.processFetchedBody(engineB, aId, aPub, body2, nowSec + 6)
        assertNotNull(state2?.netFix)
        assertEquals(43.96590, state2!!.netFix!!.lat, 1e-6)

        // Same mid fetched again returns cached state without tripping replay
        val cached2 = clientB.processFetchedBody(engineB, aId, aPub, body2, nowSec + 10)
        assertNotNull(cached2?.netFix)

        // BLE frame with stale seq=2 is rejected because NET already advanced shared rxSeq to 2
        val staleBle2 = NetLocProtocol.sealNet(
            locKey32 = locKeyAB,
            mailboxKey32 = mboxAB,
            msgId = Bytes8.fromHex("0202020202020202"),
            createdAtSec = nowSec + 11,
            srcId = aId,
            dstId = bId,
            fields = NetLocProtocol.LocFields(439658500, 286430500, 50, seq = 2L, flags = 0),
        )
        assertNull(clientB.processFetchedBody(engineB, aId, aPub, staleBle2.body.toJsonObject(), nowSec + 12))

        // Send 4 more distinct NET updates (seq=3..6); last-4 mids remain deduped while seq=3 is evicted
        val bodies = (3..6).map { i ->
            requireNotNull(
                engineA.makeNetPutRequest(bId, bPub, nowSec + 10 + i, 0, 43.9660, 28.6432, 4.0),
            ).body.toJsonObject()
        }
        for ((idx, b) in bodies.withIndex()) {
            assertNotNull(clientB.processFetchedBody(engineB, aId, aPub, b, nowSec + 20 + idx))
        }
        // body2 (seq=2) was evicted from last-4 -> hits shared rxSeq=6 replay check -> null
        assertNull(clientB.processFetchedBody(engineB, aId, aPub, body2, nowSec + 30))
        // seq=3..6 (bodies[0..3]) are still in last-4 -> return cached state
        assertNotNull(clientB.processFetchedBody(engineB, aId, aPub, bodies[0], nowSec + 31))
        assertNotNull(clientB.processFetchedBody(engineB, aId, aPub, bodies[3], nowSec + 32))
        assertTrue(clientB.processFetchedBodyResult(engineB, aId, aPub, bodies[3], nowSec + 33) is NetLocClient.FetchResult.Unchanged)

        // BLE loc_* counters stay isolated from NET netloc_* counters
        assertEquals(1, engineA.locTxCount)
        assertEquals(5, engineA.netlocPutCount)
        assertEquals(1, engineB.locRxCount)
        assertEquals(0, engineB.locDropCount)
        assertEquals(5, engineB.netlocRxCount)
        assertEquals(3, engineB.netlocDropCount)
    }
}
