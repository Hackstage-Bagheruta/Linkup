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
 * ANNOUNCE-KEY-FETCH, receive-side: the fetched key has to be the thing that makes the desk's **real**
 * signed frame verify — and a fetch that failed or returned junk must leave the phone unable to verify
 * anything, so nothing unverified ever reaches the UI.
 *
 * The bytes are the repository's own fixtures, not invented ones (`fixtures/org/desk_frame.debug.json`):
 *  - `sample_frame` — a real 183 B organizer BCAST (38 header + 81 payload + 64 signature) signed by
 *    `fixtures/org/desk_key.debug.json#test_key` (key_id 7);
 *  - `live_capture` — the REAL, verbatim 51-byte capture from the live desk, signature absent, which
 *    must never verify;
 *  - the live desk's public half (`key_id 1`, pk `fc7eba49…`, `src_id 332fdabfc91856f6`) from
 *    `docs/ops/ANNOUNCE-KEY-TRUST.md` §1.
 */
class FetchedOrgKeyVerificationTest {

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    private val deskPk = "fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b"
    private val deskSrcId = "332fdabfc91856f6"
    private val nowSec = 1_797_132_100L

    private class ScriptedTransport(private val body: String, private val status: Int = 200) : DeviceApiTransport {
        var calls = 0
            private set

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            calls += 1
            return DeviceApiHttpResult(status, body)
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

    private fun fetchedFetcher(key: OrganizerKey): OrgKeysFetcher {
        val body = JSONObject()
            .put("schema", "linkup-org-keys-v1")
            .put("ttl_sec", 1800)
            .put(
                "keys",
                org.json.JSONArray().put(
                    JSONObject()
                        .put("key_id", key.keyId)
                        .put("pk", key.publicKey.toLowerHex())
                        .put("src_id", key.expectedSrcId.toHex())
                        .put("label", key.label),
                ),
            )
            .toString()
        return OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = ScriptedTransport(body),
            clockSec = { nowSec },
        )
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

    @Test
    fun aFetchedKeyIsWhatMakesTheRealFrameVerify() {
        val key = testKey()
        val store = OrgKeyStore()
        val fetcher = fetchedFetcher(key)
        val outcome = fetcher.refresh()
        assertTrue("the desk's answer must be accepted, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        store.trustFetched((outcome as OrgKeyFetchOutcome.Fetched).keys)

        val frame = (FrameCodec.decode(sampleBytes()) as FrameDecodeResult.Ok).frame
        assertEquals("key_id sits at payload[0]", key.keyId, frame.bcastKeyId)
        assertEquals(BcastKind.ALERT, frame.bcastKind)
        val verdict = store.verifyBroadcast(frame)
        assertTrue("a fetched key must verify the real 183 B frame, got $verdict", verdict is BroadcastVerifyResult.Valid)
        assertEquals(key.keyId, (verdict as BroadcastVerifyResult.Valid).key.keyId)
    }

    @Test
    fun withoutTheFetchedKeyTheFrameIsDroppedAndNothingIsDisplayed() {
        val store = OrgKeyStore() // what a build with an empty org_keys.json has today
        val delivered = ArrayList<LinkUpFrame>()
        val engine = relayEngine(store, delivered)

        val outcome = engine.onReceiveRaw(sampleBytes())
        assertTrue("an unknown key must drop the frame, got $outcome", outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertTrue("nothing may be rendered without a trusted key", delivered.isEmpty())
    }

    @Test
    fun withTheFetchedKeyTheSameFrameIsDelivered() {
        val store = OrgKeyStore()
        store.trustFetched((fetchedFetcher(testKey()).refresh() as OrgKeyFetchOutcome.Fetched).keys)
        val delivered = ArrayList<LinkUpFrame>()
        val engine = relayEngine(store, delivered)

        val outcome = engine.onReceiveRaw(sampleBytes())
        assertFalse("the verified frame must not be dropped, got $outcome", outcome is ReceiveOutcome.Drop)
        assertEquals(1, delivered.size)
        assertEquals(
            frameFixture().getJSONObject("sample_frame").getString("text"),
            delivered.single().bcastBodyText,
        )
    }

    @Test
    fun aFailedFetchLeavesTheFrameUnverifiable() {
        // The desk answers 500 (a rotating origin, a proxy error, an offline phone): trust must NOT widen,
        // so the very same frame that verified above now renders nothing.
        val store = OrgKeyStore()
        val failedFetcher = OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = ScriptedTransport("{\"error\":\"boom\"}", status = 500),
            clockSec = { nowSec },
        )
        val failed = failedFetcher.refresh()
        assertTrue(failed is OrgKeyFetchOutcome.Failed)
        assertTrue("a failure installs nothing", failedFetcher.cachedKeys().isEmpty())
        store.trustFetched(failedFetcher.cachedKeys())

        val delivered = ArrayList<LinkUpFrame>()
        val engine = relayEngine(store, delivered)
        val outcome = engine.onReceiveRaw(sampleBytes())
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertTrue(delivered.isEmpty())
    }

    @Test
    fun oneTamperedByteFailsEvenWithTheFetchedKey() {
        val store = OrgKeyStore()
        store.trustFetched((fetchedFetcher(testKey()).refresh() as OrgKeyFetchOutcome.Fetched).keys)
        val tampered = sampleBytes()
        val tamper = frameFixture().getJSONObject("sample_frame").getJSONObject("tamper")
        tampered[tamper.getInt("offset")] =
            (tampered[tamper.getInt("offset")].toInt() xor tamper.getInt("xor")).toByte()

        val frame = (FrameCodec.decode(tampered) as FrameDecodeResult.Ok).frame
        val verdict = store.verifyBroadcast(frame)
        assertEquals(BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE), verdict)
    }

    @Test
    fun theTruncatedLiveCaptureNeverVerifiesEvenWithAPublishedKey() {
        // A 51-byte capture is not a frame: it decodes as a drop, so no amount of trusted keys helps.
        val decoded = FrameCodec.decode(liveCaptureBytes())
        assertTrue("the truncated capture must not decode, got $decoded", decoded is FrameDecodeResult.Drop)
        val store = OrgKeyStore()
        val deskBody = JSONObject()
            .put("schema", "linkup-org-keys-v1")
            .put(
                "keys",
                org.json.JSONArray().put(JSONObject().put("key_id", 1).put("pk", deskPk).put("src_id", deskSrcId)),
            )
            .toString()
        val fetcher = OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = ScriptedTransport(deskBody),
            clockSec = { nowSec },
        )
        store.trustFetched((fetcher.refresh() as OrgKeyFetchOutcome.Fetched).keys)
        val delivered = ArrayList<LinkUpFrame>()
        val outcome = relayEngine(store, delivered).onReceiveRaw(liveCaptureBytes())
        assertTrue(outcome is ReceiveOutcome.Drop)
        assertTrue(delivered.isEmpty())
    }

    /** A BCAST frame carrying an ALERT body, with the signature the caller supplies. */
    private fun bcastFrame(
        srcId: String,
        keyId: Int,
        body: String,
        signature: ByteArray,
        msgId: String = "0011223344556677",
    ): LinkUpFrame {
        val bodyBytes = body.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + bodyBytes.size)
        payload[0] = keyId.toByte()
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(bodyBytes, 0, payload, 2, bodyBytes.size)
        return LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex(msgId),
            createdAt = nowSec,
            ttlSec = BleSpec.DEFAULT_BCAST_TTL_SEC,
            srcId = Bytes8.fromHex(srcId),
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = signature,
        )
    }

    @Test
    fun theLiveDeskKeyIsBoundBySrcIdAndStillRefusesAForgedSignature() {
        // The desk signs with key_id 1, colliding with the bundled demo key. With both present, a frame
        // that *claims* the desk's src_id but is signed with another key is BAD_SIGNATURE — the fetched
        // candidate makes the phone verify the desk, not trust it.
        assertEquals(
            "the live desk's src_id is SHA-256(pk)[0..8]",
            deskSrcId,
            Ed25519Crypto.orgSrcId(deskPk.hexToBytes()).toHex(),
        )

        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")))
        store.trustFetched(listOf(OrganizerKey(1, deskPk.hexToBytes(), "Nibiru desk")))

        // Any 32-byte seed: the phone never has the desk's, which is the whole reason it exposes only pk.
        val forgedSeed = testKey().publicKey.copyOf()
        val unsigned = bcastFrame(deskSrcId, 1, "Water point at the Nibiru main gate is out of order", ByteArray(0))
        val forged = unsigned.copy(signature = Ed25519Crypto.sign(forgedSeed, FrameCodec.signedBytes(unsigned)))
        assertEquals(
            "a signature from another key can never pass as the desk's",
            BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE),
            store.verifyBroadcast(forged),
        )
    }

    @Test
    fun bothTheBundledAndTheFetchedKeyStayUsableAtTheSameKeyId() {
        // No silent revocation: the demo key the build bundled keeps working, and the desk's key works
        // right beside it, because src_id picks the candidate.
        val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val demoPkBytes = Ed25519Crypto.publicKeyFromSeed(demoSeed)
        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPkBytes, "Demo")))
        store.trustFetched(listOf(OrganizerKey(1, deskPk.hexToBytes(), "Nibiru desk")))

        val unsigned = bcastFrame(
            srcId = Ed25519Crypto.orgSrcId(demoPkBytes).toHex(),
            keyId = 1,
            body = "Demo organizer announcement from the phone",
            signature = ByteArray(0),
            msgId = "8899aabbccddeeff",
        )
        val demoFrame = unsigned.copy(signature = Ed25519Crypto.sign(demoSeed, FrameCodec.signedBytes(unsigned)))

        val verdict = store.verifyBroadcast(demoFrame)
        assertTrue("the bundled demo key must keep verifying, got $verdict", verdict is BroadcastVerifyResult.Valid)
        assertEquals("Demo", (verdict as BroadcastVerifyResult.Valid).key.label)
    }
}
