package org.linkup.app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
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
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File

/**
 * ANNOUNCE-KEY: what a debug build must do with the desk's key, and what it must keep refusing.
 *
 * The bytes come from `fixtures/org/desk_frame.debug.json`:
 *  - `sample_frame` is a real 183 B organizer BCAST (38 header + 81 payload + 64 signature) — the exact
 *    geometry of the live desk frame `2ade93b8bb642440` in docs/ops/ORG-DESK-QA.md §4.4 — signed by the
 *    test-only key in `fixtures/org/desk_key.debug.json#test_key`.
 *  - `live_capture` is the REAL capture, verbatim: 51 of those 183 bytes, signature absent.
 *
 * What is under test is the trust predicate, not the fixture: a store holding the desk public key
 * verifies the frame and rejects one flipped byte; a store holding the demo key (or nothing) never does.
 */
class DeskTrustAnchorTest {

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

    private fun repoFile(relative: String): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, relative).exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, relative)
        assertTrue("expected $relative in the worktree", file.exists())
        return file
    }

    private fun keyFixture(): JSONObject = JSONObject(repoFile("fixtures/org/desk_key.debug.json").readText())

    private fun frameFixture(): JSONObject = JSONObject(repoFile("fixtures/org/desk_frame.debug.json").readText())

    private fun sampleDoc(): JSONObject = frameFixture().getJSONObject("sample_frame")

    private fun storeWith(vararg keys: OrganizerKey): OrgKeyStore = OrgKeyStore(keys.toList())

    private fun testKey(): OrganizerKey {
        val t = keyFixture().getJSONObject("test_key")
        return OrganizerKey(
            keyId = t.getInt("key_id"),
            publicKey = t.getString("pk_hex").hexToBytes(),
            label = t.getString("label"),
        )
    }

    private fun sampleFrame(): LinkUpFrame {
        val decoded = FrameCodec.decode(sampleDoc().getString("hex").hexToBytes())
        assertTrue("the 183 B sample frame must decode, got $decoded", decoded is FrameDecodeResult.Ok)
        return (decoded as FrameDecodeResult.Ok).frame
    }

    @Test
    fun debugAnchorThatHoldsTheDeskKeyVerifiesTheFrame() {
        val key = testKey()
        val frame = sampleFrame()
        assertEquals("payload_len sits at header offset 36", 81, frame.payload.size)
        assertEquals("key_id sits at payload[0]", key.keyId, frame.bcastKeyId)
        val result = storeWith(key).verifyBroadcast(frame)
        assertTrue("a store holding the desk key must verify the desk frame, got $result",
            result is BroadcastVerifyResult.Valid)
        assertEquals(key, (result as BroadcastVerifyResult.Valid).key)
        assertEquals(sampleDoc().getString("text"), frame.payload.copyOfRange(2, frame.payload.size).toString(Charsets.UTF_8))
    }

    @Test
    fun oneTamperedPayloadByteIsRejected() {
        val key = testKey()
        val tamper = sampleDoc().getJSONObject("tamper")
        val bytes = sampleDoc().getString("hex").hexToBytes()
        val offset = tamper.getInt("offset")
        bytes[offset] = (bytes[offset].toInt() xor tamper.getInt("xor")).toByte()
        val decoded = FrameCodec.decode(bytes)
        assertTrue("a single flipped byte keeps the frame decodable, got $decoded", decoded is FrameDecodeResult.Ok)
        val result = storeWith(key).verifyBroadcast((decoded as FrameDecodeResult.Ok).frame)
        assertEquals("one flipped body byte must fail Ed25519",
            BroadcastVerifyResult.Invalid(DropReason.BAD_SIGNATURE), result)
    }

    @Test
    fun demoKeyAloneFailsOnSrcIdNotOnTheSignature() {
        // The live desk's own shape: key_id 1, signed by a key that is not the demo key.
        val key = testKey()
        val seed = keyFixture().getJSONObject("test_key").getString("seed_hex").hexToBytes()
        val body = sampleDoc().getString("text").toByteArray(Charsets.UTF_8)
        val payload = byteArrayOf(1, BcastKind.ALERT.code) + body
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8(sampleDoc().getString("hex").substring(12, 28).hexToBytes()),
            createdAt = 1_797_132_047L,
            ttlSec = 1800,
            srcId = Ed25519Crypto.orgSrcId(key.publicKey),
            dstId = BleSpec.BROADCAST_ID,
            payload = payload,
        )
        val signed = unsigned.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned)))

        val demoOnly = OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer Test Key 1 (debug only)")
        assertEquals("a demo-key phone must fail the src_id binding first, never report a bad signature",
            BroadcastVerifyResult.Invalid(DropReason.ORGANIZER_SOURCE), storeWith(demoOnly).verifyBroadcast(signed))
        assertEquals("an empty (release) store drops the frame before any crypto",
            BroadcastVerifyResult.Invalid(DropReason.UNKNOWN_KEY), storeWith().verifyBroadcast(signed))
    }

    @Test
    fun theRealTruncatedCaptureNeverVerifies() {
        val live = frameFixture().getJSONObject("live_capture")
        val bytes = live.getString("hex").hexToBytes()
        assertEquals("the capture is 51 of 183 bytes", 51, bytes.size)
        assertEquals(81, live.getJSONObject("header").getInt("payload_len"))
        assertEquals(183, live.getInt("expected_total_bytes"))

        val decoded = FrameCodec.decode(bytes)
        assertTrue("a 51-byte prefix of a 183-byte frame must not decode, got $decoded",
            decoded is FrameDecodeResult.Drop)
        assertEquals(DropReason.LENGTH_MISMATCH, (decoded as FrameDecodeResult.Drop).reason)
    }

    @Test
    fun fixtureTestKeyIsDerivedAndCannotCollideWithTheDemoKey() {
        val t = keyFixture().getJSONObject("test_key")
        val pk = t.getString("pk_hex").hexToBytes()
        assertFalse("the test key must never occupy key_id 1 (the bundled demo key)", t.getInt("key_id") == 1)
        assertEquals(t.getString("src_id_hex"), Ed25519Crypto.orgSrcId(pk).toHex())
        assertEquals(t.getString("pk_hex"), Ed25519Crypto.publicKeyFromSeed(t.getString("seed_hex").hexToBytes()).toLowerHex())
    }
}
