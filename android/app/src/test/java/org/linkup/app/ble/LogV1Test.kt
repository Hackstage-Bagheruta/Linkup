package org.linkup.app.ble

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.hexToBytes
import java.io.File
import java.nio.file.Files

/**
 * Verifies LOG-v1 JSONL contract (task a3771a73):
 * - Serializes EVERY ONE of the 14 canonical event types and parses back as valid JSON
 *   with all 12 required keys present (including explicit JSON null for nullable fields)
 * - Enforces 5 MB ring-file cap without splitting JSON lines mid-object
 * - Verifies clear() empties file cleanly
 */
class LogV1Test {

    private val idA = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val idB = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val idC = Bytes8.fromHex("c3c3c3c3c3c3c3c3")
    private val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
    private val testPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a".hexToBytes()

    private val requiredKeys = listOf(
        "v", "ts_ms", "dev", "os", "ev",
        "msg_id", "type", "hop", "src", "dst", "peer", "detail",
    )

    @Test
    fun all14EventTypesSerializeAndParseBackWithAllRequiredKeys() {
        val dir = Files.createTempDirectory("linkup-logv1-test").toFile()
        try {
            val file = File(dir, "linkup-log-v1.jsonl")
            var clock = 1797064800000L
            val store = JsonlRingLogStore(file)
            val logger = LogV1Logger(ownUserId = idC, store = store, clockMs = { clock++ }, enabled = true)

            val msg = LinkUpFrame(
                type = FrameType.MSG,
                flags = BleSpec.FLAG_NEEDS_RECEIPT,
                hopCount = 1,
                maxHops = 2,
                msgId = Bytes8.fromHex("0102030405060708"),
                createdAt = 1797064800L,
                ttlSec = 3600,
                srcId = idA,
                dstId = idC,
                hopTrace = listOf(idB),
                payload = "hi C".toByteArray(),
            )
            val msgBytes = FrameCodec.encode(msg)

            val receipt = LinkUpFrame(
                type = FrameType.RECEIPT,
                hopCount = 0,
                maxHops = 2,
                msgId = Bytes8.fromHex("1112131415161718"),
                createdAt = 1797064805L,
                ttlSec = 3600,
                srcId = idC,
                dstId = idA,
                payload = msg.msgId.bytes,
            )

            val orgEngine = RelayEngine(idA, OrgKeyStore(listOf(OrganizerKey(1, testPk, "Org"))), { 1797064800L })
            val bcast = orgEngine.originateSignedBroadcast(
                keyId = 1,
                seed32 = testSeed,
                kind = BcastKind.ALERT,
                bodyUtf8 = "Main stage delayed 15 min",
                nowSec = 1797064800L,
                msgId = Bytes8.fromHex("0b0b0b0b0b0b0b0b"),
            )
            val relayedMsg = FrameCodec.withRelayHop(
                msg.copy(hopCount = 0, hopTrace = emptyList()),
                idB,
            )

            // Emit all 14 canonical LOG-v1 events plus TE-0 addendum relay_stats
            logger.advStart()
            logger.scanStart()
            logger.peerSeen(idB, -64)
            logger.gattConnect(idB, mtu = 185, usableWriteSize = 182)
            logger.gattDisconnect(idB, "drain_complete")
            logger.txFrame(msg, idB, chunks = 4)
            logger.txDone(msg, idB)
            logger.rxFrame(msgBytes, idB)
            logger.drop(msgBytes, "duplicate", idB)
            logger.deliver(msg, idB)
            logger.relayEnqueue(relayedMsg, idA)
            logger.receiptRx(receipt, msg.msgId, queuePruned = true, peerId = idB)
            logger.bcastVerify(bcast, ok = true, keyId = 1, peerId = idB)
            logger.hllEstimate("Main Stage", 42)
            logger.relayStats(mapOf("policy" to "baseline", "tx_frames" to 3))
            // PAIR-ACK (513d0bd2): the two delivery-diagnostic events, same detail keys as iOS.
            val friendAck = LinkUpFrame(
                type = FrameType.FRIEND_ACK,
                hopCount = 0,
                maxHops = 2,
                msgId = Bytes8.fromHex("2122232425262728"),
                createdAt = 1797064806L,
                ttlSec = 3600,
                srcId = idC,
                dstId = idA,
                payload = "ack".toByteArray(),
            )
            logger.pairingAckQueued(
                frame = friendAck,
                peerId = idA,
                hasIdentifiedLink = false,
                transportRunning = true,
                backgroundScan = false,
                activeSessions = 3,
                windowSec = BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC,
            )
            logger.pairingAckTxPath(
                frame = friendAck,
                peerId = idA,
                path = "identity-connect",
                hadIdentifiedLink = false,
                msSinceReq = 1_240L,
            )
            logger.radarPlot(idA, mapOf("halo_b" to "le100", "rssi_override" to true))

            val lines = store.readAllLines()
            assertEquals("Expected all canonical + addendum events", LogV1Event.entries.size, lines.size)

            val seenEvents = LinkedHashSet<String>()
            for ((idx, line) in lines.withIndex()) {
                assertFalse("JSONL line $idx must be single-line", line.contains("\n"))
                val obj = JSONObject(line)
                for (k in requiredKeys) {
                    assertTrue("Line $idx missing required key '$k'", obj.has(k))
                }
                assertEquals(1, obj.getInt("v"))
                assertEquals("android", obj.getString("os"))
                assertEquals(idC.toHex(), obj.getString("dev"))
                assertEquals(1797064800000L + idx, obj.getLong("ts_ms"))
                val ev = obj.getString("ev")
                seenEvents.add(ev)
                val detail = obj.getJSONObject("detail")

                when (ev) {
                    "peer_seen" -> {
                        assertEquals(idB.toHex(), obj.getString("peer"))
                        assertEquals(-64, detail.getInt("rssi"))
                    }
                    "gatt_connect" -> {
                        assertEquals(185, detail.getInt("mtu"))
                        assertEquals(182, detail.getInt("w"))
                    }
                    "gatt_disconnect" -> assertEquals("drain_complete", detail.getString("reason"))
                    "tx_frame" -> {
                        assertEquals(4, detail.getInt("chunks"))
                        assertEquals("MSG", obj.getString("type"))
                        assertEquals(msg.msgId.toHex(), obj.getString("msg_id"))
                    }
                    "rx_frame" -> assertEquals(msgBytes.size, detail.getInt("bytes"))
                    "drop" -> assertEquals("duplicate", detail.getString("reason"))
                    "deliver" -> {
                        val trace = detail.getJSONArray("hop_trace")
                        assertEquals(1, trace.length())
                        assertEquals(idB.toHex(), trace.getString(0))
                    }
                    "relay_enqueue" -> assertEquals(1, obj.getInt("hop"))
                    "receipt_rx" -> {
                        assertEquals("RECEIPT", obj.getString("type"))
                        assertEquals(msg.msgId.toHex(), detail.getString("acked_msg_id"))
                        assertTrue(detail.getBoolean("queue_pruned"))
                    }
                    "bcast_verify" -> {
                        assertEquals("BCAST", obj.getString("type"))
                        assertTrue(detail.getBoolean("ok"))
                        assertEquals(1, detail.getInt("key_id"))
                    }
                    "hll_estimate" -> {
                        assertEquals("Main Stage", detail.getString("stage"))
                        assertEquals(42, detail.getInt("est"))
                    }
                    "radar_plot" -> {
                        assertEquals("le100", detail.getString("halo_b"))
                        assertTrue(detail.getBoolean("rssi_override"))
                        assertEquals(idA.toHex(), obj.getString("peer"))
                    }
                    "relay_stats" -> {
                        assertEquals("baseline", detail.getString("policy"))
                        assertEquals(3, detail.getInt("tx_frames"))
                    }
                    "pairing_ack_queued" -> {
                        assertEquals("FRIEND_ACK", obj.getString("type"))
                        assertEquals(friendAck.msgId.toHex(), obj.getString("msg_id"))
                        assertEquals(idA.toHex(), obj.getString("peer"))
                        assertFalse(detail.getBoolean("had_identified_link"))
                        assertTrue(detail.getBoolean("transport_running"))
                        assertFalse(detail.getBoolean("background_scan"))
                        assertEquals(3, detail.getInt("active_sessions"))
                        assertEquals(BleSpec.MAX_OUTBOUND_CONNECTIONS - 3, detail.getInt("free_slots"))
                        assertEquals(30, detail.getInt("window_s"))
                    }
                    "pairing_ack_tx_path" -> {
                        assertEquals("FRIEND_ACK", obj.getString("type"))
                        assertEquals(idA.toHex(), obj.getString("peer"))
                        assertEquals("identity-connect", detail.getString("path"))
                        assertFalse(detail.getBoolean("had_identified_link"))
                        assertEquals(1_240L, detail.getLong("ms_since_req"))
                    }

                }
            }

            assertEquals(LogV1Event.entries.map { it.wireName }.toSet(), seenEvents)

            // Verify clear()
            store.clear()
            assertEquals(0L, store.sizeBytes())
            assertEquals(0, store.lineCount())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun ringLogStoreEnforcesByteCapOnCleanLineBoundaries() {
        val dir = Files.createTempDirectory("linkup-ring-test").toFile()
        try {
            val file = File(dir, "ring.jsonl")
            val capBytes = 2048L
            var ts = 1000L
            val store = JsonlRingLogStore(file, maxBytes = capBytes)
            val logger = LogV1Logger(ownUserId = idA, store = store, clockMs = { ts++ }, enabled = true)

            // Write 40 lines (~6 KB > 2 KB cap)
            for (i in 0 until 40) {
                logger.hllEstimate("Stage-$i", i)
            }
            assertTrue("File size ${store.sizeBytes()} must stay <= cap $capBytes", store.sizeBytes() <= capBytes)

            val lines = store.readAllLines()
            assertTrue("Must retain recent lines after rotation", lines.isNotEmpty())
            // Every retained line must parse as valid JSON and the newest event must be present
            for (line in lines) {
                val obj = JSONObject(line)
                assertEquals(1, obj.getInt("v"))
                assertEquals("hll_estimate", obj.getString("ev"))
            }
            val lastObj = JSONObject(lines.last())
            assertEquals("Stage-39", lastObj.getJSONObject("detail").getString("stage"))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun bcastVerifyEmitsFalseBeforeDropOnForgedBroadcast() {
        val dir = Files.createTempDirectory("linkup-bcast-log").toFile()
        try {
            val store = JsonlRingLogStore(File(dir, "bcast.jsonl"))
            val logger = LogV1Logger(ownUserId = idC, store = store, clockMs = { 1797064800000L }, enabled = true)
            val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Org")))
            val rx = RelayEngine(
                ownUserId = idC,
                orgKeyStore = keys,
                clockSec = { 1797064800L },
                listener = object : org.linkup.app.protocol.RelayEventListener {
                    override fun onBroadcastVerifyResult(
                        frame: LinkUpFrame,
                        ok: Boolean,
                        keyId: Int,
                        reason: org.linkup.app.protocol.DropReason?,
                    ) {
                        logger.bcastVerify(frame, ok, keyId, idB, reason?.wireName)
                    }
                },
            )
            val orgSrc = Ed25519Crypto.orgSrcId(testPk)
            val forged = LinkUpFrame(
                type = FrameType.BCAST,
                msgId = Bytes8.fromHex("0b0b0b0b0b0b0b0b"),
                createdAt = 1797064800L,
                ttlSec = 1800,
                srcId = orgSrc,
                dstId = BleSpec.BROADCAST_ID,
                payload = byteArrayOf(0x01, 0x01) + "Forged".toByteArray(),
                signature = ByteArray(64) { 0x55 },
            )
            val out = rx.onReceiveRaw(FrameCodec.encode(forged), 1797064800L)
            assertEquals("drop:bad_signature", out.wireLabel)

            val lines = store.readAllLines()
            assertEquals(1, lines.size)
            val obj = JSONObject(lines[0])
            assertEquals("bcast_verify", obj.getString("ev"))
            assertFalse(obj.getJSONObject("detail").getBoolean("ok"))
            assertEquals(1, obj.getJSONObject("detail").getInt("key_id"))
        } finally {
            dir.deleteRecursively()
        }
    }
}
