package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Verifies Android NET-LOC (task 7bab3c55) byte-for-byte against `core/netloc/traces/netloc_vectors.json`.
 */
class NetLocProtocolTest {

    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"),
            File("../$relativePath"),
            File(relativePath),
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath from cwd=${File(".").absolutePath}")
    }

    private fun loadVectors(): JSONObject =
        JSONObject(resolveRepoFile("core/netloc/traces/netloc_vectors.json").readText(Charsets.UTF_8))

    private data class TestKeys(
        val aPriv: ByteArray,
        val aPub: ByteArray,
        val bPriv: ByteArray,
        val bPub: ByteArray,
    )

    private fun loadTestKeys(): TestKeys {
        val root = JSONObject(resolveRepoFile("fixtures/ble-v1.3.json").readText(Charsets.UTF_8))
        val tk = root.getJSONObject("test_keys")
        val a = tk.getJSONObject("x25519_a")
        val b = tk.getJSONObject("x25519_b")
        return TestKeys(
            aPriv = a.getString("private_hex").hexToBytes(),
            aPub = a.getString("public_hex").hexToBytes(),
            bPriv = b.getString("private_hex").hexToBytes(),
            bPub = b.getString("public_hex").hexToBytes(),
        )
    }

    @Test
    fun mailboxesAndReaderEpochsMatchCanonicalVectors() {
        val root = loadVectors()
        val k = loadTestKeys()
        val shared = requireNotNull(V13Crypto.x25519SharedSecret(k.aPriv, k.bPub))

        val mailboxes = root.getJSONArray("mailboxes")
        for (i in 0 until mailboxes.length()) {
            val v = mailboxes.getJSONObject(i)
            val src = Bytes8.fromHex(v.getString("src_id"))
            val dst = Bytes8.fromHex(v.getString("dst_id"))
            val unix = v.getLong("unix")
            val mboxKey = NetLocProtocol.deriveMailboxKey(shared, src, dst)
            assertEquals("mailbox_key #$i", v.getString("mailbox_key_hex"), mboxKey.toLowerHex())
            val epoch = NetLocProtocol.epochOf(unix)
            assertEquals("epoch #$i", v.getLong("epoch"), epoch)
            assertEquals("mailbox #$i", v.getString("mailbox"), NetLocProtocol.mailboxId(mboxKey, epoch))
        }

        val epochs = root.getJSONArray("reader_epochs")
        for (i in 0 until epochs.length()) {
            val v = epochs.getJSONObject(i)
            val expArr = v.getJSONArray("expected")
            val expected = (0 until expArr.length()).map { expArr.getLong(it) }
            assertEquals("reader_epochs #$i", expected, NetLocProtocol.readerEpochs(v.getLong("now")))
        }
    }

    @Test
    fun pathsAndPutSealMatchCanonicalVectors() {
        val root = loadVectors()
        val k = loadTestKeys()
        val shared = requireNotNull(V13Crypto.x25519SharedSecret(k.aPriv, k.bPub))
        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")

        val paths = root.getJSONArray("paths")
        for (i in 0 until paths.length()) {
            val v = paths.getJSONObject(i)
            val p = if (v.isNull("path")) null else v.opt("path") as? String
            assertEquals("path #$i", v.getBoolean("valid"), NetLocProtocol.isMailboxPath(p))
        }

        val puts = root.getJSONArray("put")
        for (i in 0 until puts.length()) {
            val v = puts.getJSONObject(i)
            val id = v.getString("id")
            val src = Bytes8.fromHex(v.getString("src_id"))
            val dst = Bytes8.fromHex(v.getString("dst_id"))
            val fObj = v.getJSONObject("fields")
            val fields = NetLocProtocol.LocFields(
                latE7 = fObj.getInt("latE7"),
                lonE7 = fObj.getInt("lonE7"),
                accuracyDm = fObj.getInt("accuracyDm"),
                seq = fObj.getLong("seq"),
                flags = fObj.getInt("flags"),
            )
            val exp = v.getJSONObject("expected")
            val expBody = exp.getJSONObject("body")
            val msgId = Bytes8.fromHex(expBody.getString("mid"))
            val createdAt = expBody.getLong("ts")
            val nonce = requireNotNull(NetLocProtocol.b64uDecodeStrict(expBody.getString("n")))
            val myPriv = if (src == aId) k.aPriv else k.bPriv
            val peerPub = if (src == aId) k.bPub else k.aPub
            val locKey = requireNotNull(V13Crypto.deriveLocKey(myPriv, peerPub, src, dst)).key32
            val mboxKey = NetLocProtocol.deriveMailboxKey(shared, src, dst)
            val actual = NetLocProtocol.sealNet(
                locKey32 = locKey,
                mailboxKey32 = mboxKey,
                msgId = msgId,
                createdAtSec = createdAt,
                srcId = src,
                dstId = dst,
                fields = fields,
                nonce12 = nonce,
            )
            assertEquals("$id path", exp.getString("path"), actual.path)
            assertEquals("$id v", expBody.getInt("v"), actual.body.v)
            assertEquals("$id mid", expBody.getString("mid"), actual.body.mid)
            assertEquals("$id ts", expBody.getLong("ts"), actual.body.ts)
            assertEquals("$id n", expBody.getString("n"), actual.body.n)
            assertEquals("$id c", expBody.getString("c"), actual.body.c)
        }
    }

    @Test
    fun openNetBodyMatchesCanonicalVectors() {
        val root = loadVectors()
        val k = loadTestKeys()
        val aId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val openArr = root.getJSONArray("open")
        for (i in 0 until openArr.length()) {
            val v = openArr.getJSONObject(i)
            val id = v.getString("id")
            val src = Bytes8.fromHex(v.getString("src_id"))
            val dst = Bytes8.fromHex(v.getString("dst_id"))
            val myPriv = if (src == aId) k.aPriv else k.bPriv
            val peerPub = if (src == aId) k.bPub else k.aPub
            val locKey = requireNotNull(V13Crypto.deriveLocKey(myPriv, peerPub, src, dst)).key32
            val bodyObj = v.optJSONObject("body")
            val res = NetLocProtocol.openNetBody(
                locKey32 = locKey,
                bodyObj = bodyObj,
                srcId = src,
                dstId = dst,
                nowSec = v.getLong("now"),
            )
            val exp = v.getJSONObject("expected")
            if (exp.getBoolean("ok")) {
                assertTrue("$id expected ok", res is NetLocProtocol.OpenResult.Ok)
                val valObj = exp.getJSONObject("value")
                val actual = (res as NetLocProtocol.OpenResult.Ok).value
                assertEquals("$id latE7", valObj.getInt("latE7"), actual.latE7)
                assertEquals("$id lonE7", valObj.getInt("lonE7"), actual.lonE7)
                assertEquals("$id accuracyDm", valObj.getInt("accuracyDm"), actual.accuracyDm)
                assertEquals("$id seq", valObj.getLong("seq"), actual.seq)
                assertEquals("$id flags", valObj.getInt("flags"), actual.flags)
            } else {
                assertTrue("$id expected err", res is NetLocProtocol.OpenResult.Err)
                assertEquals("$id err", exp.getString("error"), (res as NetLocProtocol.OpenResult.Err).error)
            }
        }
    }

    @Test
    fun decisionStopAndReceiverMatchCanonicalVectors() {
        val root = loadVectors()
        val decArr = root.getJSONArray("decision")
        for (i in 0 until decArr.length()) {
            val v = decArr.getJSONObject(i)
            val id = v.getString("id")
            val inp = v.getJSONObject("input")
            val fixObj = inp.optJSONObject("ownFix")
            val out = NetLocProtocol.netDecision(
                NetLocProtocol.NetDecisionInput(
                    now = inp.getLong("now"),
                    netEnabled = inp.getBoolean("netEnabled"),
                    online = inp.getBoolean("online"),
                    appForeground = inp.getBoolean("appForeground"),
                    friendHasKey = inp.getBoolean("friendHasKey"),
                    friendInBle = inp.getBoolean("friendInBle"),
                    sharingEnabled = inp.getBoolean("sharingEnabled"),
                    radarOpen = inp.getBoolean("radarOpen"),
                    netReqUntil = if (inp.isNull("netReqUntil")) null else inp.getLong("netReqUntil"),
                    ownFix = fixObj?.let { NetLocProtocol.OwnFix(it.getDouble("age"), it.getDouble("accuracyM")) },
                    lastPutAt = if (inp.isNull("lastPutAt")) null else inp.getLong("lastPutAt"),
                    lastGetAt = if (inp.isNull("lastGetAt")) null else inp.getLong("lastGetAt"),
                )
            )
            val exp = v.getJSONObject("expected")
            assertEquals("$id get", exp.getBoolean("get"), out.get)
            assertEquals("$id reason", exp.getString("reason"), out.reason)
            if (exp.isNull("put")) {
                assertNull("$id put", out.put)
            } else {
                val ep = exp.getJSONObject("put")
                assertNotNull("$id put", out.put)
                assertEquals("$id put.flags", ep.getInt("flags"), out.put!!.flags)
                assertEquals("$id put.coords", ep.getBoolean("coords"), out.put!!.coords)
            }
        }

        val stopArr = root.getJSONArray("stop")
        for (i in 0 until stopArr.length()) {
            val v = stopArr.getJSONObject(i)
            val inp = v.getJSONObject("input")
            val friendsArr = inp.getJSONArray("friends")
            val friends = (0 until friendsArr.length()).map { idx ->
                val f = friendsArr.getJSONObject(idx)
                NetLocProtocol.StopFriend(
                    idHex = f.getString("id"),
                    hasKey = f.getBoolean("hasKey"),
                    lastCoordsPutAt = if (f.isNull("lastCoordsPutAt")) null else f.getLong("lastCoordsPutAt"),
                )
            }
            val expArr = v.getJSONArray("expected")
            val expected = (0 until expArr.length()).map { expArr.getString(it) }
            assertEquals(v.getString("id"), expected, NetLocProtocol.netStopTargets(inp.getLong("now"), friends))
        }

        val rxArr = root.getJSONArray("receiver")
        for (i in 0 until rxArr.length()) {
            val v = rxArr.getJSONObject(i)
            val id = v.getString("id")
            var state = NetLocProtocol.ReceiverState()
            val steps = v.getJSONArray("steps")
            for (sIdx in 0 until steps.length()) {
                val step = steps.getJSONObject(sIdx)
                val now = step.getLong("now")
                if (step.has("rx")) {
                    val rx = step.getJSONObject("rx")
                    state = NetLocProtocol.applyNet(
                        prev = state,
                        p = NetLocProtocol.LocFields(
                            latE7 = rx.getInt("latE7"),
                            lonE7 = rx.getInt("lonE7"),
                            accuracyDm = rx.getInt("accuracyDm"),
                            seq = rx.getLong("seq"),
                            flags = rx.getInt("flags"),
                        ),
                        createdAtSec = step.getLong("created_at"),
                        nowSec = now,
                    )
                }
                val exp = step.getJSONObject("expected")
                val answerReq = state.netReqUntil != null && now < state.netReqUntil!!
                assertEquals("$id step $sIdx answer_req", exp.getBoolean("answer_req"), answerReq)
                val fix = state.netFix
                if (exp.isNull("net_fix")) {
                    assertNull("$id step $sIdx net_fix", fix)
                } else {
                    val ef = exp.getJSONObject("net_fix")
                    assertNotNull("$id step $sIdx net_fix", fix)
                    assertEquals("$id step $sIdx lat", ef.getDouble("lat"), fix!!.lat, 1e-9)
                    assertEquals("$id step $sIdx lon", ef.getDouble("lon"), fix.lon, 1e-9)
                    assertEquals("$id step $sIdx acc", ef.getDouble("accuracyM"), fix.accuracyM, 1e-9)
                    assertEquals("$id step $sIdx createdAt", ef.getLong("createdAt"), fix.createdAt)
                    assertEquals("$id step $sIdx rxAt", ef.getLong("rxAt"), fix.rxAt)
                }
            }
        }
    }
}
