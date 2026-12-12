package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.security.MessageDigest

/**
 * Verifies Android BLE-SPEC v1.2 implementation directly against the single canonical repo
 * fixture file fixtures/ble-v1.json (main @ d94b095, LF SHA-256 d86220f3...).
 */
class CanonicalFixturesTest {

    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"), // cwd = android/app (Gradle :app:testDebugUnitTest)
            File("../$relativePath"),    // cwd = android
            File(relativePath),          // cwd = repo root
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate canonical $relativePath from cwd=${File(".").absolutePath}")
    }

    private fun loadFixtureJson(): JSONObject {
        val file = resolveRepoFile("fixtures/ble-v1.json")
        val rawText = file.readText(Charsets.UTF_8)
        val normalizedLf = rawText.replace("\r\n", "\n")
        assertEquals(
            "d86220f3ca08e9be65f0b16e0b1730537031625506773f3c0f68e8d868d33f87",
            sha256Hex(normalizedLf.toByteArray(Charsets.UTF_8)),
        )
        return JSONObject(normalizedLf)
    }

    private fun buildKeyStore(root: JSONObject): OrgKeyStore {
        val keyObj = root.getJSONObject("organizer_test_key")
        return OrgKeyStore(
            listOf(
                OrganizerKey(
                    keyId = keyObj.getInt("key_id"),
                    publicKey = keyObj.getString("public_key_hex").hexToBytes(),
                    label = "RFC 8032 Test Key 1",
                )
            )
        )
    }

    @Test
    fun identityVectorByteMatchesSpec() {
        val root = loadFixtureJson()
        val expectedHex = root.getString("identity_value_hex")
        val decoded = IdentityCodec.decode(expectedHex.hexToBytes())
        assertNotNull("IDENTITY must decode", decoded)
        assertEquals("a1a1a1a1a1a1a1a1", decoded!!.userId.toHex())
        assertEquals("Alex!", decoded.displayName)
        assertEquals(expectedHex, IdentityCodec.encode(decoded.userId, decoded.displayName).toLowerHex())
    }

    @Test
    fun organizerTestKeyMatchesRfc8032Vector1() {
        val root = loadFixtureJson()
        val keyObj = root.getJSONObject("organizer_test_key")
        val seed = keyObj.getString("seed_hex").hexToBytes()
        val expectedPk = keyObj.getString("public_key_hex")
        assertEquals(expectedPk, Ed25519Crypto.publicKeyFromSeed(seed).toLowerHex())
        assertEquals(
            "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" +
                "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
            Ed25519Crypto.sign(seed, ByteArray(0)).toLowerHex(),
        )
    }

    @Test
    fun all27CanonicalFrameVectorsMatchExactExpectedOutcome() {
        val root = loadFixtureJson()
        val keyStore = buildKeyStore(root)
        val frames = root.getJSONArray("frames")
        assertEquals("Expected 27 canonical frame vectors", 27, frames.length())

        for (i in 0 until frames.length()) {
            val v = frames.getJSONObject(i)
            val id = v.getString("id")
            val raw = v.getString("hex").hexToBytes()
            val now = v.getLong("now_unix_sec")
            val receiverId = Bytes8.fromHex(v.getString("receiver_id"))
            val expected = v.getString("expected")

            val engine = RelayEngine(
                ownUserId = receiverId,
                orgKeyStore = keyStore,
                clockSec = { now },
            )
            val seenArr = v.getJSONArray("seen_message_ids")
            val preSeen = ArrayList<Bytes8>()
            for (j in 0 until seenArr.length()) {
                preSeen.add(Bytes8.fromHex(seenArr.getString(j)))
            }
            engine.preseedSeen(preSeen, expiresAtSec = now + 3600L)

            val outcome = engine.onReceiveRaw(raw, nowSec = now)
            assertEquals("Vector '$id' outcome mismatch", expected, outcome.wireLabel)

            // Every accepted vector must re-encode byte-for-byte identically
            if (!expected.startsWith("drop:")) {
                val decoded = (FrameCodec.decode(raw) as FrameDecodeResult.Ok).frame
                assertArrayEquals("Vector '$id' re-encode mismatch", raw, FrameCodec.encode(decoded))
            }
        }
    }

    @Test
    fun forgedThenRealBroadcastSequenceDoesNotPoisonDedup() {
        val root = loadFixtureJson()
        val keyStore = buildKeyStore(root)
        val frameMap = HashMap<String, JSONObject>()
        val frames = root.getJSONArray("frames")
        for (i in 0 until frames.length()) {
            val f = frames.getJSONObject(i)
            frameMap[f.getString("id")] = f
        }

        val seqs = root.getJSONArray("sequences")
        assertTrue(seqs.length() >= 1)
        val seq = seqs.getJSONObject(0)
        assertEquals("forged_then_real", seq.getString("id"))

        val seqFrameIds = seq.getJSONArray("frames")
        val forged = frameMap[seqFrameIds.getString(0)]!!
        val real = frameMap[seqFrameIds.getString(1)]!!
        val receiverId = Bytes8.fromHex(real.getString("receiver_id"))
        val now = real.getLong("now_unix_sec")

        val engine = RelayEngine(ownUserId = receiverId, orgKeyStore = keyStore, clockSec = { now })

        val out1 = engine.onReceiveRaw(forged.getString("hex").hexToBytes(), nowSec = now)
        assertEquals("drop:bad_signature", out1.wireLabel)
        assertFalse("Forged BCAST must NOT poison seen-set", engine.isSeen(Bytes8.fromHex("0b0b0b0b0b0b0b0b"), now))

        val out2 = engine.onReceiveRaw(real.getString("hex").hexToBytes(), nowSec = now)
        assertEquals("deliver_and_relay", out2.wireLabel)
        assertTrue("Valid BCAST must be recorded in seen-set", engine.isSeen(Bytes8.fromHex("0b0b0b0b0b0b0b0b"), now))
    }

    @Test
    fun canonicalChunkTransfersReassembleAndRechunkByteIdentically() {
        val root = loadFixtureJson()
        val frameMap = HashMap<String, JSONObject>()
        val frames = root.getJSONArray("frames")
        for (i in 0 until frames.length()) {
            val f = frames.getJSONObject(i)
            frameMap[f.getString("id")] = f
        }

        val transfers = root.getJSONArray("chunk_transfers")
        assertEquals(2, transfers.length())

        for (i in 0 until transfers.length()) {
            val t = transfers.getJSONObject(i)
            val frameName = t.getString("frame")
            val mtu = t.getInt("mtu")
            val frameSeq = t.getInt("frame_seq")
            val chunksArr = t.getJSONArray("chunks_hex")
            val chunksHex = (0 until chunksArr.length()).map { chunksArr.getString(it) }
            val frameObj = frameMap[frameName]!!
            val expectedFrameBytes = frameObj.getString("hex").hexToBytes()

            // Sender re-chunking must produce identical chunk bytes
            val produced = ChunkCodec.splitFrame(expectedFrameBytes, frameSeq, BleSpec.usableWriteSize(mtu))
            assertEquals("Chunk count mismatch for $frameName", chunksHex.size, produced.size)
            for (c in chunksHex.indices) {
                assertEquals("Chunk $c mismatch for $frameName", chunksHex[c], produced[c].toLowerHex())
            }

            // Receiver reassembly
            val reassembler = ChunkReassembler()
            var lastResult: ReassemblyResult = ReassemblyResult.Pending
            var sawDiscard = false
            for (hex in chunksHex) {
                lastResult = reassembler.onChunk("conn-1", hex.hexToBytes())
                if (lastResult is ReassemblyResult.Discarded) {
                    sawDiscard = true
                }
            }

            if (frameName == "oversized") {
                assertTrue("Oversized chunk transfer must be discarded (>512 B)", sawDiscard)
            } else {
                assertTrue("Expected Complete for $frameName, got $lastResult", lastResult is ReassemblyResult.Complete)
                assertArrayEquals(
                    expectedFrameBytes,
                    (lastResult as ReassemblyResult.Complete).frameBytes,
                )
            }
        }
    }

    @Test
    fun canonicalWidgetSeedParsesUnderSpecSection54() {
        val seedFile = resolveRepoFile("fixtures/widget-seed.json")
        val root = JSONObject(seedFile.readText(Charsets.UTF_8))
        val stages = root.getJSONArray("stages")
        assertTrue(stages.length() >= 2)
        for (i in 0 until stages.length()) {
            val parsed = StageUpdateParser.parse(stages.getJSONObject(i).toString(), createdAt = 1797064800L)
            assertNotNull("Stage $i failed §5.4 parse", parsed)
        }
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).toLowerHex()
}
