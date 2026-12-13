package org.linkup.app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.deviceapi.DeviceApiHttpResult
import org.linkup.app.deviceapi.DeviceApiTransport
import org.linkup.app.deviceapi.OrgKeyFetchOutcome
import org.linkup.app.deviceapi.OrgKeysFetcher
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.BroadcastVerifyResult
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameDecodeResult
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File

/**
 * ANNOUNCE-KEY-FETCH, receive-side. This file is the deliverable for the **precedence ruling**
 * (alex-claude: FETCHED BEATS BUNDLED at a shared `key_id`, matching iOS
 * `OrganizerKeyTrustOrder` R7 = `fetched > imported > bundled`).
 *
 * The scenario it exists for, in bytes: a DEBUG build bundles the RFC 8032 demo key at `key_id 1`,
 * **whose seed is printed in this repository**, and the live desk signs at `key_id 1` too. If the
 * bundled key won that slot, anyone within BLE range could sign an "official" announcement with a
 * key everybody has and a debug phone would present it as the desk's. So once the desk's key is
 * fetched, the demo key must not be able to validate anything at that id.
 *
 * Frames: `fixtures/org/desk_frame.debug.json#sample_frame` is a real 183 B organizer BCAST signed by
 * `fixtures/org/desk_key.debug.json#test_key`; `#live_capture` is the real truncated 51-byte capture.
 * The `key_id 1` desk key below is a **test-only** seed (the real desk seed never leaves its host), so
 * the desk-vs-demo tie-break can be exercised on this platform.
 */
class FetchedOrgKeyVerificationTest {

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    /** Public by design: docs/ops/ANNOUNCE-KEY-TRUST.md §1. */
    private val deskPk = "fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b"
    private val deskSrcId = "332fdabfc91856f6"
    private val nowSec = 1_797_132_100L

    /** A stand-in for the desk's own key: 32 bytes nobody in this repo publishes. */
    private val deskSeed1 = ByteArray(32) { i -> (i * 7 + 3).toByte() }
    private val deskKey1Pk = Ed25519Crypto.publicKeyFromSeed(deskSeed1)

    private class ScriptedTransport(private val answers: MutableList<DeviceApiHttpResult>) : DeviceApiTransport {
        var calls = 0
            private set

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            calls += 1
            return if (answers.isEmpty()) DeviceApiHttpResult(0, "") else answers.removeAt(0)
        }
    }

    private fun repoFile(relative: String): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, relative).exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, relative)
        assertTrue("expected $relative in the worktree", file.exists())
        return file
    }

    private fun frameFixture(): JSONObject = JSONObject(repoFile("fixtures/org/desk_frame.debug.json").readText())

    private fun testKey(): OrganizerKey {
        val t = JSONObject(repoFile("fixtures/org/desk_key.debug.json").readText()).getJSONObject("test_key")
        return OrganizerKey(t.getInt("key_id"), t.getString("pk_hex").hexToBytes(), t.getString("label"))
    }

    private fun sampleBytes(): ByteArray = frameFixture().getJSONObject("sample_frame").getString("hex").hexToBytes()

    private fun liveCaptureBytes(): ByteArray =
        frameFixture().getJSONObject("live_capture").getString("hex").hexToBytes()

    private fun body(vararg entries: JSONObject): String {
        val arr = org.json.JSONArray()
        entries.forEach { arr.put(it) }
        return JSONObject().put("schema", "linkup-org-keys-v1").put("ttl_sec", 1800).put("keys", arr).toString()
    }

    private fun entry(key: OrganizerKey): JSONObject = JSONObject()
        .put("key_id", key.keyId)
        .put("pk", key.publicKey.toLowerHex())
        .put("src_id", key.expectedSrcId.toHex())
        .put("label", key.label)

    /** A fetcher that serves [entries] once, then a 500 (so "failed refresh" is one step away). */
    private fun fetcher(vararg entries: JSONObject): OrgKeysFetcher = OrgKeysFetcher(
        baseUrl = "https://desk.test",
        transport = ScriptedTransport(
            mutableListOf(
                DeviceApiHttpResult(200, body(*entries)),
                DeviceApiHttpResult(500, "{\"error\":\"boom\"}"),
            ),
        ),
        clockSec = { nowSec },
    )

    private fun deskKeyAt1(): OrganizerKey = OrganizerKey(1, deskKey1Pk, "Nibiru desk (test key 1)")

    private fun fetchInto(store: OrgKeyStore, vararg entries: JSONObject): OrgKeysFetcher {
        val f = fetcher(*entries)
        val outcome = f.refresh()
        assertTrue("the desk answer must be accepted, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        store.trustFetched((outcome as OrgKeyFetchOutcome.Fetched).keys)
        return f
    }

    // --- a BCAST frame carrying an ALERT body, signed by whoever the caller says ----------------

    private fun signedAlert(
        seed: ByteArray,
        keyId: Int,
        body: String,
        msgId: String,
    ): LinkUpFrame {
        val pk = Ed25519Crypto.publicKeyFromSeed(seed)
        val bodyBytes = body.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + bodyBytes.size)
        payload[0] = keyId.toByte()
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(bodyBytes, 0, payload, 2, bodyBytes.size)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex(msgId),
            createdAt = nowSec,
            ttlSec = BleSpec.DEFAULT_BCAST_TTL_SEC,
            srcId = Ed25519Crypto.orgSrcId(pk),
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(0),
        )
        return unsigned.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned)))
    }

    private fun relayEngine(store: OrgKeyStore, delivered: MutableList<LinkUpFrame>): RelayEngine = RelayEngine(
        ownUserId = Bytes8.fromHex("a1a2a3a4a5a6a7a8"),
        orgKeyStore = store,
        clockSec = { nowSec },
        listener = object : RelayEventListener {
            override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                delivered.add(frame)
            }
        },
    )

    // ==== DELIVERABLE 1: a desk-signed frame verifies after the fetch ==========================

    @Test
    fun aDeskSignedFrameVerifiesAfterTheFetchEvenAtKeyIdOne() {
        // Bound the stand-in desk key to the real live desk key's slot geometry, then serve it at 1.
        assertEquals("the live desk's src_id is SHA-256(pk)[0..8]", deskSrcId, Ed25519Crypto.orgSrcId(deskPk.hexToBytes()).toHex())

        val bundledDemo = OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer (bundled)")
        val store = OrgKeyStore(listOf(bundledDemo))
        fetchInto(store, entry(deskKeyAt1()))

        val deskFrame = signedAlert(deskSeed1, keyId = 1, body = "Gates open at 18:00", msgId = "0102030405060708")
        val verdict = store.verifyBroadcast(deskFrame)
        assertTrue("the fetched desk key must verify at key_id 1, got $verdict", verdict is BroadcastVerifyResult.Valid)
        assertEquals("Nibiru desk (test key 1)", (verdict as BroadcastVerifyResult.Valid).key.label)

        val delivered = ArrayList<LinkUpFrame>()
        val outcome = relayEngine(store, delivered).onReceiveRaw(FrameCodec.encode(deskFrame))
        assertFalse("a verified desk frame must be delivered, got $outcome", outcome is ReceiveOutcome.Drop)
        assertEquals(1, delivered.size)
    }

    @Test
    fun theRealSignedFixtureFrameVerifiesThroughTheFetchedKey() {
        // The repository's own 183 B frame, with its key arriving the way a real phone would get it.
        val key = testKey()
        val store = OrgKeyStore()
        fetchInto(store, entry(key))
        val frame = (FrameCodec.decode(sampleBytes()) as FrameDecodeResult.Ok).frame
        assertEquals("key_id sits at payload[0]", key.keyId, frame.bcastKeyId)
        val verdict = store.verifyBroadcast(frame)
        assertTrue("a fetched key must verify the real fixture frame, got $verdict", verdict is BroadcastVerifyResult.Valid)
        assertEquals(key.keyId, (verdict as BroadcastVerifyResult.Valid).key.keyId)
    }

    @Test
    fun theRealDeskRouteBodyIsReadAndItsKeyWins() {
        // Pinned VERBATIM from the real server code on feat/org-keys-endpoint (0208036), produced by:
        //   node -e 'import("./server/org/keys.mjs").then(m => console.log(JSON.stringify(
        //     m.keysResponse({ entries: [m.keyRecord({ keyId: 1, pkHex: "<live desk pk>",
        //       createdTs: 1797000000, status: "active" })], serverTime: 1797132100 }))))'
        // Note `pk_hex` (not `pk`), and the `collisions` block that states the key_id 1 resolution.
        val serverBody = """
            {"keys":[{"key_id":1,
              "pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b",
              "src_id":"332fdabfc91856f6","created_ts":1797000000,"status":"active"}],
             "authoritative_key_ids":[1],"precedence":"server_wins",
             "collisions":[{"key_id":1,"conflicts_with":"debug_bundled_demo_key",
               "bundled_pk_hex":"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
               "bundled_src_id":"21fe31dfa154a261",
               "served_pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b",
               "served_src_id":"332fdabfc91856f6","resolution":"server_wins"}],
             "server_time":1797132100}
        """.trimIndent()

        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer (bundled)")))
        val f = OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = ScriptedTransport(mutableListOf(DeviceApiHttpResult(200, serverBody))),
            clockSec = { nowSec },
        )
        val outcome = f.refresh()
        assertTrue("the real body must be accepted, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        outcome as OrgKeyFetchOutcome.Fetched
        assertEquals("one row served", 1, outcome.served)
        assertEquals("no row skipped", 0, outcome.skipped)
        assertEquals("`pk_hex` is what the wire sends", deskPk, outcome.keys.single().publicKey.toLowerHex())
        assertEquals("server_wins is recorded", "server_wins", outcome.precedence)
        store.trustFetched(outcome.keys)

        // The live desk key now owns key_id 1; the bundled demo key cannot validate there.
        assertEquals(deskPk, store.publicKeysById()[1]?.toLowerHex())
        assertEquals(
            "the demo key must not validate at a key_id the desk owns",
            BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE),
            store.verifyBroadcast(
                signedAlert(
                    "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes(),
                    1, "FIRE at the main gate", "919293a4b5c6d7e8",
                ),
            ),
        )
    }

    // ==== DELIVERABLE 2: the DEMO key is REFUSED at that id after the fetch ====================

    @Test
    fun aDemoKeySignedFrameIsRefusedAtKeyIdOneAfterTheFetch() {
        // The attack this rule exists for: the demo seed is printed in this repository, so anyone in
        // BLE range can produce this frame. After the desk key is fetched it must not be presented as
        // official — and the demo key is still *in* the bundled table, merely shadowed.
        val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val store = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(demoSeed), "Demo Organizer")))
        fetchInto(store, entry(deskKeyAt1()))

        val forged = signedAlert(demoSeed, keyId = 1, body = "FIRE at the main gate - evacuate", msgId = "1112131415161718")
        val verdict = store.verifyBroadcast(forged)
        assertEquals(
            "the repo-published demo key must not validate at a key_id the desk owns",
            BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE),
            verdict,
        )

        val delivered = ArrayList<LinkUpFrame>()
        val outcome = relayEngine(store, delivered).onReceiveRaw(FrameCodec.encode(forged))
        assertTrue("nothing stolen may be delivered, got $outcome", outcome is ReceiveOutcome.Drop)
        assertTrue("nothing may be displayed for a shadowed key", delivered.isEmpty())
    }

    @Test
    fun beforeTheFetchTheBundledDemoKeyStillVerifies() {
        // The other side of the tie-break: with no fetched key the bundled behaviour is exactly as it
        // was (no regression for the phone-to-phone Organizer Mode demo).
        val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val store = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(demoSeed), "Demo Organizer")))
        val demoFrame = signedAlert(demoSeed, keyId = 1, body = "Demo announcement", msgId = "2122232425262728")
        assertTrue(
            "the bundled demo key must keep working until a fetched key claims the id",
            store.verifyBroadcast(demoFrame) is BroadcastVerifyResult.Valid,
        )
    }

    // ==== DELIVERABLE 3: an id the server does not serve keeps working from the bundle =========

    @Test
    fun aKeyIdTheServerDoesNotServeKeepsWorkingFromTheBundledStore() {
        val bundledSeed = ByteArray(32) { i -> (200 - i).toByte() }
        val bundledKey = OrganizerKey(5, Ed25519Crypto.publicKeyFromSeed(bundledSeed), "Bundled organizer #5")
        val store = OrgKeyStore(listOf(bundledKey))
        fetchInto(store, entry(deskKeyAt1())) // the desk serves only key_id 1

        val frame = signedAlert(bundledSeed, keyId = 5, body = "Water point moved", msgId = "3132333435363738")
        val verdict = store.verifyBroadcast(frame)
        assertTrue("an unclaimed key_id must still verify from the bundle, got $verdict", verdict is BroadcastVerifyResult.Valid)
        assertEquals("Bundled organizer #5", (verdict as BroadcastVerifyResult.Valid).key.label)
    }

    // ==== DELIVERABLE 4: a fetch failure changes nothing about precedence ======================

    @Test
    fun aFailedRefreshKeepsTheLastGoodFetchedKeyWinning() {
        val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val store = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(demoSeed), "Demo Organizer")))
        val f = fetchInto(store, entry(deskKeyAt1()))

        // The next round fails (500). Trust must not move: the fetched key still owns key_id 1 ...
        val failed = f.refresh(nowSec = nowSec + 99_999)
        assertTrue("expected a failure, got $failed", failed is OrgKeyFetchOutcome.Failed)
        assertEquals(1, (failed as OrgKeyFetchOutcome.Failed).keptKeys.size)
        store.trustFetched(failed.keptKeys)

        assertTrue(
            "the last good fetched key must keep verifying",
            store.verifyBroadcast(signedAlert(deskSeed1, 1, "Closing gate at 02:00", "4142434445464748"))
                is BroadcastVerifyResult.Valid,
        )
        assertEquals(
            "and the demo key must stay refused",
            BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE),
            store.verifyBroadcast(signedAlert(demoSeed, 1, "FIRE at the main gate", "5152535455565758")),
        )
    }

    @Test
    fun withNoFetchEverTheBundledKeyIsTheOnlyOneThatVerifies() {
        // Same failure, but there was never a good answer: precedence is unchanged from today.
        val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val store = OrgKeyStore(listOf(OrganizerKey(1, Ed25519Crypto.publicKeyFromSeed(demoSeed), "Organizer #1")))
        val failing = OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = ScriptedTransport(mutableListOf(DeviceApiHttpResult(0, ""))),
            clockSec = { nowSec },
        )
        assertTrue(failing.refresh() is OrgKeyFetchOutcome.Failed)
        store.trustFetched(failing.cachedKeys())

        assertTrue(
            "with nothing fetched the bundled key is unchanged",
            store.verifyBroadcast(signedAlert(demoSeed, 1, "Bundled announcement", "6162636465666768"))
                is BroadcastVerifyResult.Valid,
        )
        assertTrue(
            "and an unknown frame is still dropped",
            relayEngine(store, ArrayList()).onReceiveRaw(sampleBytes()) is ReceiveOutcome.Drop,
        )
    }

    // ==== the earlier guarantees, unchanged ===================================================

    @Test
    fun withoutAnyKeyTheFrameIsDroppedAndNothingIsDisplayed() {
        val delivered = ArrayList<LinkUpFrame>()
        val outcome = relayEngine(OrgKeyStore(), delivered).onReceiveRaw(sampleBytes())
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertTrue("nothing may be rendered without a trusted key", delivered.isEmpty())
    }

    @Test
    fun oneTamperedByteFailsEvenWithTheFetchedKey() {
        val store = OrgKeyStore()
        fetchInto(store, entry(testKey()))
        val tampered = sampleBytes()
        val tamper = frameFixture().getJSONObject("sample_frame").getJSONObject("tamper")
        tampered[tamper.getInt("offset")] =
            (tampered[tamper.getInt("offset")].toInt() xor tamper.getInt("xor")).toByte()
        val frame = (FrameCodec.decode(tampered) as FrameDecodeResult.Ok).frame
        assertEquals(BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE), store.verifyBroadcast(frame))
    }

    @Test
    fun theTruncatedLiveCaptureNeverVerifiesEvenWithTheLiveDeskKeyPublished() {
        val store = OrgKeyStore()
        fetchInto(
            store,
            JSONObject().put("key_id", 1).put("pk", deskPk).put("src_id", deskSrcId),
        )
        assertEquals("the live desk key is trusted", deskPk, store.fetched().single().publicKey.toLowerHex())
        assertTrue("the truncated capture must not decode", FrameCodec.decode(liveCaptureBytes()) is FrameDecodeResult.Drop)
        val delivered = ArrayList<LinkUpFrame>()
        val outcome = relayEngine(store, delivered).onReceiveRaw(liveCaptureBytes())
        assertTrue(outcome is ReceiveOutcome.Drop)
        assertTrue(delivered.isEmpty())
    }

    @Test
    fun aSignatureFromAnotherKeyCannotPassAsTheDesk() {
        // A frame that *claims* the live desk's src_id but is signed with a key the phone does have.
        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")))
        store.trustFetched(listOf(OrganizerKey(1, deskPk.hexToBytes(), "Nibiru desk")))
        val forgedSeed = testKey().publicKey.copyOf()
        val bodyBytes = "Water point at the Nibiru main gate is out of order".toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + bodyBytes.size)
        payload[0] = 1
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(bodyBytes, 0, payload, 2, bodyBytes.size)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex("718293a4b5c6d7e8"),
            createdAt = nowSec,
            ttlSec = BleSpec.DEFAULT_BCAST_TTL_SEC,
            srcId = Bytes8.fromHex(deskSrcId),
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(0),
        )
        val forged = unsigned.copy(signature = Ed25519Crypto.sign(forgedSeed, FrameCodec.signedBytes(unsigned)))
        assertEquals(
            "a signature from another key can never pass as the desk's",
            BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE),
            store.verifyBroadcast(forged),
        )
    }
}
