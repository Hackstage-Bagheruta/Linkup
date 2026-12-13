package org.linkup.app.protocol

import org.junit.Assert.*
import org.junit.Test
import org.json.JSONObject
import java.io.File

class HeatmapProtocolTest {
    private fun bytes(hex: String) = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    @Test fun canonicalFrameDecodesAndRoundTrips() {
        val raw = bytes("010300000200a1a2a3a4a5a6a7a86b1d91e0012c21fe31dfa154a261ffffffffffffffff00180106016b1d91e02042fffff1ffffffffffffffffffffffffc768078529b41f8a2ee0272e788c1cc1852d85ba4aa88320acb8ce457bc0e0685b2f5b4647d5babd6bd0d6835516f320941d8f8f4729fec7df2184767fb08c07")
        val result = FrameCodec.decode(raw)
        assertTrue(result is FrameDecodeResult.Ok)
        val frame = (result as FrameDecodeResult.Ok).frame
        assertArrayEquals(raw, FrameCodec.encode(frame))
        val snapshot = HeatmapProtocol.decodePayload(frame.payload, frame.createdAt)!!
        assertEquals(32, snapshot.levels.size)
        assertEquals(listOf(4, 2, null, null, null, null, null, 1), snapshot.levels.take(8))
    }

    @Test fun rejectsInvalidNibblesPaddingTimestampAndKey() {
        val valid = bytes("0106016b1d91e003420f")
        val timestamp = 1797100000L
        assertNotNull(HeatmapProtocol.decodePayload(valid, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid, timestamp + 1))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[0] = 0 }, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[8] = 0x52 }, timestamp))
        assertNull(HeatmapProtocol.decodePayload(valid.copyOf().apply { this[9] = 0x00 }, timestamp))
    }

    @Test fun futureSnapshotsApplyOnlyWithinSixtySeconds() {
        val createdAt = 1797100000L
        assertTrue(HeatmapProtocol.isApplicable(createdAt, createdAt))
        assertTrue(HeatmapProtocol.isApplicable(createdAt, createdAt - 60))
        assertFalse(HeatmapProtocol.isApplicable(createdAt, createdAt - 61))
        assertTrue("past snapshots are never rejected here", HeatmapProtocol.isApplicable(createdAt, createdAt + 3600))
        assertEquals(60L, HeatmapProtocol.FUTURE_SKEW_SEC)
    }

    @Test fun sharedFramesReplayAndVerify() {
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText())
        val publicKey = bytes(vectors.getJSONObject("test_keys").getJSONObject("org_key_1").getString("pubkey_hex"))
        val keys = OrgKeyStore(listOf(OrganizerKey(1, publicKey, "test")))
        val frames = vectors.getJSONArray("frames")
        for (i in 0 until frames.length()) {
            val vector = frames.getJSONObject(i)
            val raw = bytes(vector.getString("frame_hex"))
            val decoded = FrameCodec.decode(raw)
            assertTrue(vector.getString("name"), decoded is FrameDecodeResult.Ok)
            val frame = (decoded as FrameDecodeResult.Ok).frame
            assertArrayEquals(vector.getString("name"), raw, FrameCodec.encode(frame))
            assertTrue(vector.getString("name"), keys.verifyBroadcast(frame) is BroadcastVerifyResult.Valid)
            val snapshot = HeatmapProtocol.decodePayload(frame.payload, frame.createdAt)!!
            val expected = vector.getJSONObject("expected").getJSONArray("levels")
            assertEquals(expected.length(), snapshot.levels.size)
            for (j in 0 until expected.length()) {
                assertEquals(if (expected.isNull(j)) null else expected.getInt(j), snapshot.levels[j])
            }
        }
    }

    @Test fun tamperedFrameCannotPoisonDedupOrEnterRelayQueue() {
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText())
        val publicKey = bytes(vectors.getJSONObject("test_keys").getJSONObject("org_key_1").getString("pubkey_hex"))
        val raw = bytes(vectors.getJSONArray("frames").getJSONObject(0).getString("frame_hex"))
        val relay = RelayEngine(Bytes8(bytes("1111111111111111")), OrgKeyStore(listOf(OrganizerKey(1, publicKey, "test"))))
        val tampered = raw.copyOf().apply { this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte() }
        assertEquals(ReceiveOutcome.Drop(DropReason.BAD_SIGNATURE), relay.onReceiveRaw(tampered, 1797100010))
        assertEquals(0, relay.outboundQueueSize(1797100010))
        assertTrue(relay.onReceiveRaw(raw, 1797100010) is ReceiveOutcome.DeliverAndRelay)
        assertEquals(1, relay.outboundQueueSize(1797100010))
    }

    @Test fun fetchedFrameIsQueuedUnchanged() {
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText())
        val publicKey = bytes(vectors.getJSONObject("test_keys").getJSONObject("org_key_1").getString("pubkey_hex"))
        val raw = bytes(vectors.getJSONArray("frames").getJSONObject(0).getString("frame_hex"))
        val relay = RelayEngine(Bytes8(bytes("1111111111111111")), OrgKeyStore(listOf(OrganizerKey(1, publicKey, "test"))))
        val result = relay.onReceiveRaw(raw, 1797100010, locallyFetched = true)
        assertTrue(result is ReceiveOutcome.DeliverAndRelay)
        assertArrayEquals(raw, FrameCodec.encode((result as ReceiveOutcome.DeliverAndRelay).relayedFrame))
    }

    @Test fun invalidSharedFramesAreRejectedByReceivePipeline() {
        val vectors = JSONObject(File("../../core/heatmap/traces/heatmap_vectors.json").readText())
        val pk = bytes(vectors.getJSONObject("test_keys").getJSONObject("org_key_1").getString("pubkey_hex"))
        val cases = vectors.getJSONArray("decode_errors")
        val reasons = mapOf("bad_key_id" to DropReason.BROADCAST_KIND, "unknown_key_id" to DropReason.UNKNOWN_KEY,
            "bad_payload_ver" to DropReason.PAYLOAD_LEN, "timestamp_mismatch" to DropReason.PAYLOAD_LEN,
            "invalid_level_nibble" to DropReason.PAYLOAD_LEN, "invalid_padding_nibble" to DropReason.PAYLOAD_LEN,
            "invalid_zone_count" to DropReason.PAYLOAD_LEN, "src_id_reserved" to DropReason.SOURCE,
            "bad_ttl" to DropReason.TTL, "bad_signature" to DropReason.BAD_SIGNATURE,
            "expired" to DropReason.EXPIRED)
        for (i in 0 until cases.length()) {
            val v = cases.getJSONObject(i); val raw = bytes(v.getString("frame_hex"))
            val expected = v.getString("expected_reason")
            // A GET response must be a HEATMAP; another valid BCAST kind belongs to another handler.
            if (expected == "bad_kind") {
                val decoded = FrameCodec.decode(raw)
                assertTrue(decoded !is FrameDecodeResult.Ok || decoded.frame.bcastKind != BcastKind.HEATMAP)
                continue
            }
            if (expected == "future_timestamp") {
                // PARITY-FIX-1 D4: the relay pipeline uses the generic 300 s skew, so a 61 s future
                // HEATMAP is delivered/relayed; HEAT.md §5.5 rejects it where the snapshot is applied.
                val frame = (FrameCodec.decode(raw) as FrameDecodeResult.Ok).frame
                val nowSec = v.getLong("now_sec")
                assertFalse("${v.getString("name")}: store gate", HeatmapProtocol.isApplicable(frame.createdAt, nowSec))
                val outcome = RelayEngine(
                    Bytes8(bytes("1111111111111111")),
                    OrgKeyStore(listOf(OrganizerKey(1, pk, "test"))),
                ).onReceiveRaw(raw, nowSec)
                assertTrue("${v.getString("name")}: pipeline must not drop it", outcome is ReceiveOutcome.Deliver ||
                    outcome is ReceiveOutcome.DeliverAndRelay)
                continue
            }
            val engine = RelayEngine(Bytes8(bytes("1111111111111111")), OrgKeyStore(listOf(OrganizerKey(1, pk, "test"))))
            assertEquals(v.getString("name"), ReceiveOutcome.Drop(reasons[expected] ?: error("unmapped $expected")), engine.onReceiveRaw(raw, v.getLong("now_sec")))
            assertEquals(v.getString("name"), 0, engine.outboundQueueSize(v.getLong("now_sec")))
        }
    }
}
