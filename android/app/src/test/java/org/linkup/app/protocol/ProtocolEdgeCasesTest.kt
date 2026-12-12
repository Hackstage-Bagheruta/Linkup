package org.linkup.app.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.PeerSessionRegistry

/**
 * Verifies BLE-SPEC v1.2 Android-specific edge cases, 3-phone A->B->C store-and-forward + RECEIPT,
 * sent_to drain/cooldown, MTU 517 clamping, IDENTITY offset slicing, QR RFC 3986, and queue caps.
 */
class ProtocolEdgeCasesTest {

    private val idA = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val idB = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val idC = Bytes8.fromHex("c3c3c3c3c3c3c3c3")
    private val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
    private val testPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a".hexToBytes()

    @Test
    fun android14Mtu517ClampsUsableWriteSizeTo512() {
        assertEquals(20, BleSpec.usableWriteSize(23))
        assertEquals(20, BleSpec.usableWriteSize(10)) // floor at MIN_MTU 23
        assertEquals(182, BleSpec.usableWriteSize(185))
        // Android 14+ auto-negotiates MTU 517; 517 - 3 = 514 MUST be clamped to 512!
        assertEquals(512, BleSpec.usableWriteSize(517))
        assertEquals(512, BleSpec.usableWriteSize(527))

        // Verify a 510-byte frame chunks cleanly with max chunk <= 512 bytes at MTU 517
        val bigFrame = ByteArray(510) { 0x42 }
        val chunks = ChunkCodec.splitFrame(bigFrame, frameSeq = 1, usableWriteSize = BleSpec.usableWriteSize(517))
        assertEquals(2, chunks.size)
        assertTrue(chunks.all { it.size <= 512 })
    }

    @Test
    fun identityOffsetSlicingWorksAtMtu23() {
        val longName = "FestivalAttendeeWithLongName1234" // 32 bytes UTF-8
        val encoded = IdentityCodec.encode(idA, longName)
        assertEquals(41, encoded.size)

        // First ATT Read at MTU 23 returns bytes 0..21 (22 bytes); second ATT Read Blob asks offset=22
        val slice0 = IdentityCodec.sliceForRead(encoded, 0)!!
        assertEquals(41, slice0.size)
        val slice22 = IdentityCodec.sliceForRead(encoded, 22)!!
        assertEquals(19, slice22.size)
        assertArrayEquals(encoded, slice0.copyOfRange(0, 22) + slice22)

        assertEquals(0, IdentityCodec.sliceForRead(encoded, 41)!!.size)
        assertNull(IdentityCodec.sliceForRead(encoded, 42))
        assertNull(IdentityCodec.sliceForRead(encoded, -1))
    }

    @Test
    fun chunkReassemblerEnforcesMinLengthTimeoutAndDisconnect() {
        var nowMs = 1_000L
        val r = ChunkReassembler(timeoutMs = 10_000L, clockMs = { nowMs })

        // < 5 bytes discarded (§4)
        assertTrue(r.onChunk("c1", byteArrayOf(0, 1, 0, 1)) is ReassemblyResult.Discarded)
        // chunk_count == 0 discarded
        assertTrue(r.onChunk("c1", byteArrayOf(0, 1, 0, 0, 0x41)) is ReassemblyResult.Discarded)
        // chunk_idx >= chunk_count discarded
        assertTrue(r.onChunk("c1", byteArrayOf(0, 1, 2, 2, 0x41)) is ReassemblyResult.Discarded)

        // Start 2-chunk transfer, advance clock > 10 s -> discarded
        assertEquals(ReassemblyResult.Pending, r.onChunk("c1", byteArrayOf(0, 9, 0, 2, 0x41, 0x42)))
        assertEquals(1, r.activeBufferCount())
        nowMs += 10_001L
        assertEquals(0, r.activeBufferCount())

        // Disconnect clears partial buffer
        assertEquals(ReassemblyResult.Pending, r.onChunk("c2", byteArrayOf(0, 9, 0, 2, 0x41, 0x42)))
        assertEquals(1, r.activeBufferCount())
        r.onDisconnect("c2")
        assertEquals(0, r.activeBufferCount())
    }

    @Test
    fun endToEndThreePhoneStoreAndForwardWithHopTraceAndReceipt() {
        val now = 1797064800L
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Test Org")))

        val deliveredAtC = ArrayList<LinkUpFrame>()
        val receiptAtA = ArrayList<Pair<LinkUpFrame, Bytes8>>()

        val nodeA = RelayEngine(
            ownUserId = idA,
            orgKeyStore = keys,
            clockSec = { now },
            listener = object : RelayEventListener {
                override fun onReceiptDelivered(receiptFrame: LinkUpFrame, ackedMsgId: Bytes8) {
                    receiptAtA.add(receiptFrame to ackedMsgId)
                }
            },
        )
        val nodeB = RelayEngine(ownUserId = idB, orgKeyStore = keys, clockSec = { now })
        val nodeC = RelayEngine(
            ownUserId = idC,
            orgKeyStore = keys,
            clockSec = { now },
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    deliveredAtC.add(frame)
                }
            },
        )

        // 1. A originates MSG -> C
        val msg = nodeA.originateMessage(
            dstUserId = idC,
            text = "Meet at Main Stage!",
            needsReceipt = true,
            nowSec = now,
        )
        assertEquals(1, nodeA.outboundQueueSize(now))

        // 2. A connects to B over MTU 23 (W = 20), drains eligible frames
        val aToB = nodeA.eligibleFramesFor(idB, now)
        assertEquals(1, aToB.size)
        val rxB = ChunkReassembler()
        var frameAtB: ByteArray? = null
        for (chunk in ChunkCodec.splitFrame(aToB[0].encodedBytes, 1, BleSpec.usableWriteSize(23))) {
            val res = rxB.onChunk("A", chunk)
            if (res is ReassemblyResult.Complete) frameAtB = res.frameBytes
        }
        nodeA.markSentTo(msg.msgId, idB)
        assertEquals("A queue for B must drain to 0 via sent_to", 0, nodeA.eligibleFramesFor(idB, now).size)

        // 3. B receives -> relays with hop_count=1 and B in Hop Trace
        val outB = nodeB.onReceiveRaw(frameAtB!!, now)
        assertTrue(outB is ReceiveOutcome.Relay)
        val relayed = (outB as ReceiveOutcome.Relay).relayedFrame
        assertEquals(1, relayed.hopCount)
        assertEquals(listOf(idB), relayed.hopTrace)
        // B must NOT send relayed frame back to A (src_id == A)
        assertEquals(0, nodeB.eligibleFramesFor(idA, now).size)

        // 4. B connects to C -> delivers MSG -> C emits RECEIPT
        val bToC = nodeB.eligibleFramesFor(idC, now)
        assertEquals(1, bToC.size)
        val outC = nodeC.onReceiveRaw(bToC[0].encodedBytes, now)
        assertTrue(outC is ReceiveOutcome.Deliver)
        assertEquals(1, deliveredAtC.size)
        assertEquals("Meet at Main Stage!", deliveredAtC[0].msgText)

        val traceDisplay = FrameCodec.formatHopTrace(deliveredAtC[0], idC) { uid ->
            when (uid) {
                idA -> "Alex"
                else -> null
            }
        }
        assertEquals("Alex \u2192 b2b2b2b2 \u2192 me", traceDisplay)

        val receipt = (outC as ReceiveOutcome.Deliver).emittedReceipt
        assertNotNull("C must emit RECEIPT when NEEDS_RECEIPT set", receipt)

        // 5. C -> B -> A returns RECEIPT, removing MSG from A's outbound queue (§6.2)
        val cToB = nodeC.eligibleFramesFor(idB, now)
        assertEquals(1, cToB.size)
        val outB2 = nodeB.onReceiveRaw(cToB[0].encodedBytes, now)
        assertTrue(outB2 is ReceiveOutcome.Relay)
        val bToA = nodeB.eligibleFramesFor(idA, now)
        assertEquals(1, bToA.size)
        val outA = nodeA.onReceiveRaw(bToA[0].encodedBytes, now)
        assertTrue(outA is ReceiveOutcome.Deliver)
        assertEquals(1, receiptAtA.size)
        assertEquals(msg.msgId, receiptAtA[0].second)
        assertEquals("MSG must be removed from A outbound queue after RECEIPT", 0, nodeA.outboundQueueSize(now))
    }

    @Test
    fun signedBroadcastSurvivesTwoRelaysAndVerifiesAtHop2() {
        val now = 1797064800L
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Festival Org")))
        val orgNode = RelayEngine(idA, keys, { now })
        val relay1 = RelayEngine(idB, keys, { now })
        val relay2 = RelayEngine(idC, keys, { now })
        val finalNode = RelayEngine(Bytes8.fromHex("d4d4d4d4d4d4d4d4"), keys, { now })

        val bcast = orgNode.originateSignedBroadcast(
            keyId = 1,
            seed32 = testSeed,
            kind = BcastKind.STAGE_UPDATE,
            bodyUtf8 = """{"stage":"Main","act":"Signal Coast","queue_min":12,"crowd":3}""",
            nowSec = now,
        )
        val raw0 = FrameCodec.encode(bcast)

        val r1 = relay1.onReceiveRaw(raw0, now) as ReceiveOutcome.DeliverAndRelay
        assertEquals("Signal Coast", r1.parsedStageUpdate?.act)
        assertEquals(1, r1.relayedFrame.hopCount)

        val r2 = relay2.onReceiveRaw(FrameCodec.encode(r1.relayedFrame), now) as ReceiveOutcome.DeliverAndRelay
        assertEquals(2, r2.relayedFrame.hopCount)

        // At hop_count == 2 == max_hops, finalNode delivers but does NOT relay further
        val r3 = finalNode.onReceiveRaw(FrameCodec.encode(r2.relayedFrame), now)
        assertTrue(r3 is ReceiveOutcome.Deliver)
        assertEquals(3, finalNode.stageUpdates()["Main"]?.crowd)
    }

    @Test
    fun qrCodecUsesRfc3986Percent20AndRejectsUnknownVersion() {
        val pairUri = QrPayloadCodec.encodeFriendPair(idA, "Alex Smith!")
        assertEquals("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Smith%21", pairUri)
        assertFalse("Must never encode space as '+'", pairUri.contains('+'))

        val parsedPair = QrPayloadCodec.parse(pairUri) as QrParseResult.Ok
        assertEquals(QrPayload.FriendPair(idA, "Alex Smith!"), parsedPair.payload)

        val orgUri = QrPayloadCodec.encodeOrgKey(1, testPk, "Main Org")
        assertEquals("linkup://org?v=1&kid=1&pk=${testPk.toLowerHex()}&l=Main%20Org", orgUri)
        val parsedOrg = QrPayloadCodec.parse(orgUri) as QrParseResult.Ok
        assertEquals(QrPayload.OrgKey(1, testPk, "Main Org"), parsedOrg.payload)

        val badVer = QrPayloadCodec.parse("linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex")
        assertTrue(badVer is QrParseResult.Error)
    }

    @Test
    fun peerRegistryRpaRotationAnd10sCooldown() {
        var nowMs = 1_000L
        val reg = PeerSessionRegistry(clockMs = { nowMs })
        reg.onIdentityResolved("AA:BB:CC:DD:EE:01", PeerIdentity(idB, "Bob"), rssi = -55)
        assertTrue(reg.canConnectForTransfer(idB, hasEligibleFrames = true))

        // Drain -> 10s cooldown kicks in
        reg.onPeerDrained(idB)
        assertFalse(reg.canConnectForTransfer(idB, hasEligibleFrames = true))

        // RPA rotates MAC -> still keyed by user_id B, cooldown preserved
        reg.onIdentityResolved("11:22:33:44:55:99", PeerIdentity(idB, "Bob"), rssi = -52)
        assertEquals(idB, reg.userIdForAddress("11:22:33:44:55:99"))
        assertFalse(reg.canConnectForTransfer(idB, hasEligibleFrames = true))

        // New eligible frame queued -> immediately bypasses 10s cooldown (§3.3)
        reg.onNewFrameQueued()
        assertTrue(reg.canConnectForTransfer(idB, hasEligibleFrames = true))

        // Drain again, wait 10s -> allowed again
        reg.onPeerDrained(idB)
        nowMs += BleSpec.PEER_COOLDOWN_MS
        assertTrue(reg.canConnectForTransfer(idB, hasEligibleFrames = true))
    }

    @Test
    fun outboundQueueCap256EvictsEarliestExpiringFirst() {
        val now = 1797064800L
        val engine = RelayEngine(idA, OrgKeyStore(), { now })

        // Insert 256 frames with ttl = 100..355; earliest expiring is ttl = 100
        val first = engine.originateMessage(idB, "m0", ttlSec = 100, nowSec = now)
        for (i in 1 until BleSpec.OUTBOUND_QUEUE_CAP) {
            engine.originateMessage(idB, "m$i", ttlSec = 100 + i, nowSec = now)
        }
        assertEquals(BleSpec.OUTBOUND_QUEUE_CAP, engine.outboundQueueSize(now))

        // 257th frame with longer TTL must evict earliest-expiring frame (first)
        val extra = engine.originateMessage(idB, "extra", ttlSec = 3600, nowSec = now)
        assertEquals(BleSpec.OUTBOUND_QUEUE_CAP, engine.outboundQueueSize(now))
        val queuedIds = engine.eligibleFramesFor(idB, now).map { it.msgId }.toSet()
        assertFalse("Earliest-expiring frame must be evicted at cap 256", queuedIds.contains(first.msgId))
        assertTrue("Newest frame must remain queued", queuedIds.contains(extra.msgId))
    }

    @Test
    fun zeroMaxHopsOnlyWritesToFinalRecipient() {
        val now = 1797064800L
        val engine = RelayEngine(idA, OrgKeyStore(), { now })
        val directOnly = engine.originateMessage(idC, "direct only", maxHops = 0, nowSec = now)

        assertEquals(0, engine.eligibleFramesFor(idB, now).size)
        val toC = engine.eligibleFramesFor(idC, now)
        assertEquals(1, toC.size)
        assertEquals(directOnly.msgId, toC[0].msgId)
    }

    @Test
    fun seenSetCap4096EvictsEarliestExpiringFirst() {
        val now = 1797064800L
        val engine = RelayEngine(idA, OrgKeyStore(), { now })
        val earliest = Bytes8.fromHex("0000000000000001")
        engine.preseedSeen(listOf(earliest), expiresAtSec = now + 10L)

        val batch = (2..BleSpec.SEEN_SET_CAP).map { i ->
            Bytes8(
                byteArrayOf(
                    0, 0, 0, 0,
                    ((i ushr 24) and 0xFF).toByte(),
                    ((i ushr 16) and 0xFF).toByte(),
                    ((i ushr 8) and 0xFF).toByte(),
                    (i and 0xFF).toByte(),
                )
            )
        }
        engine.preseedSeen(batch, expiresAtSec = now + 3600L)
        assertEquals(BleSpec.SEEN_SET_CAP, engine.seenSetSize(now))

        val extra = Bytes8.fromHex("000000000000ffff")
        engine.preseedSeen(listOf(extra), expiresAtSec = now + 7200L)
        assertEquals(BleSpec.SEEN_SET_CAP, engine.seenSetSize(now))
        assertFalse(engine.isSeen(earliest, now))
        assertTrue(engine.isSeen(extra, now))
    }

    @Test
    fun runtimePermissionsMatchAndroidApiLevels() {
        val api30 = org.linkup.app.ble.BlePermissions.requiredPermissions(30).toSet()
        assertTrue(api30.contains("android.permission.ACCESS_FINE_LOCATION"))
        assertFalse(api30.contains("android.permission.BLUETOOTH_SCAN"))

        val api31 = org.linkup.app.ble.BlePermissions.requiredPermissions(31).toSet()
        assertTrue(api31.contains("android.permission.BLUETOOTH_SCAN"))
        assertTrue(api31.contains("android.permission.BLUETOOTH_ADVERTISE"))
        assertTrue(api31.contains("android.permission.BLUETOOTH_CONNECT"))
        assertFalse(api31.contains("android.permission.POST_NOTIFICATIONS"))

        val api35 = org.linkup.app.ble.BlePermissions.requiredPermissions(35).toSet()
        assertTrue(api35.contains("android.permission.POST_NOTIFICATIONS"))
    }
}
