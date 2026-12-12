package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.NetLocProtocol
import org.linkup.app.protocol.V13Crypto

class NetLocClientTest {

    @Test
    fun disabledByDefaultAndDedupesUnchangedMidBeforeReplayCheck() {
        val defaultClient = NetLocClient()
        assertFalse(defaultClient.isEnabled())

        val client = NetLocClient(NetLocConfig(enabled = true, baseUrl = "http://127.0.0.1:8080"))
        val aPriv = V13Crypto.generateX25519PrivateKey()
        val aPub = V13Crypto.x25519PublicFromPrivate(aPriv)
        val bPriv = V13Crypto.generateX25519PrivateKey()
        val bPub = V13Crypto.x25519PublicFromPrivate(bPriv)

        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val bId = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
        val locKeyAB = requireNotNull(V13Crypto.deriveLocKey(aPriv, bPub, aId, bId)).key32
        val locKeyBA = requireNotNull(V13Crypto.deriveLocKey(bPriv, aPub, aId, bId)).key32
        val shared = requireNotNull(V13Crypto.x25519SharedSecret(aPriv, bPub))
        val mboxKey = NetLocProtocol.deriveMailboxKey(shared, aId, bId)

        val put = NetLocProtocol.sealNet(
            locKey32 = locKeyAB,
            mailboxKey32 = mboxKey,
            msgId = Bytes8.fromHex("0102030405060708"),
            createdAtSec = 1_700_000_000L,
            srcId = aId,
            dstId = bId,
            fields = NetLocProtocol.LocFields(439658500, 286430500, 50, seq = 1L, flags = NetLocProtocol.FLAG_REQ),
        )
        val bodyJson = put.body.toJsonObject()

        val first = client.processFetchedBody(aId, bId, locKeyBA, bodyJson, nowSec = 1_700_000_005L)
        assertNotNull(first?.netFix)
        assertEquals(43.96585, first!!.netFix!!.lat, 1e-6)

        // Same mid fetched again on 15s poll returns cached state without tripping seq replay.
        val sameMid = client.processFetchedBody(aId, bId, locKeyBA, bodyJson, nowSec = 1_700_000_020L)
        assertNotNull(sameMid?.netFix)

        // Different mid with stale/replayed seq <= 1 is rejected.
        val replayPut = NetLocProtocol.sealNet(
            locKey32 = locKeyAB,
            mailboxKey32 = mboxKey,
            msgId = Bytes8.fromHex("1112131415161718"),
            createdAtSec = 1_700_000_025L,
            srcId = aId,
            dstId = bId,
            fields = NetLocProtocol.LocFields(439658500, 286430500, 50, seq = 1L, flags = 0),
        )
        assertNull(client.processFetchedBody(aId, bId, locKeyBA, replayPut.body.toJsonObject(), nowSec = 1_700_000_026L))
    }
}
