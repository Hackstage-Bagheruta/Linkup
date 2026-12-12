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
                override fun onReceiptDelivered(receiptFrame: LinkUpFrame, ackedMsgId: Bytes8, queuePruned: Boolean) {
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

    @Test
    fun gate1F103TwoHopBoundaryAndStopAtMaxHops() {
        val now = 1797064800L
        val idD = Bytes8.fromHex("d4d4d4d4d4d4d4d4")
        val idE = Bytes8.fromHex("e5e5e5e5e5e5e5e5")
        val keys = OrgKeyStore()

        val nodeA = RelayEngine(idA, keys, { now })
        val nodeB = RelayEngine(idB, keys, { now })
        val nodeC = RelayEngine(idC, keys, { now })
        val nodeD = RelayEngine(idD, keys, { now })

        val msg = nodeA.originateMessage(idD, "2-hop hello", maxHops = 2, nowSec = now)
        val hop1 = (nodeB.onReceiveRaw(FrameCodec.encode(msg), now) as ReceiveOutcome.Relay).relayedFrame
        assertEquals(1, hop1.hopCount)
        val hop2 = (nodeC.onReceiveRaw(FrameCodec.encode(hop1), now) as ReceiveOutcome.Relay).relayedFrame
        assertEquals(2, hop2.hopCount)
        assertEquals(listOf(idB, idC), hop2.hopTrace)

        // At hop_count == max_hops (2), C MUST NOT send to non-dst peer E, ONLY to dst D
        assertEquals(0, nodeC.eligibleFramesFor(idE, now).size)
        assertEquals(1, nodeC.eligibleFramesFor(idD, now).size)

        val deliveredD = nodeD.onReceiveRaw(FrameCodec.encode(hop2), now)
        assertTrue(deliveredD is ReceiveOutcome.Deliver)
        assertEquals(
            "a1a1a1a1 \u2192 b2b2b2b2 \u2192 c3c3c3c3 \u2192 me",
            FrameCodec.formatHopTrace((deliveredD as ReceiveOutcome.Deliver).frame, idD) { null },
        )
    }

    @Test
    fun gate1F105RelayPrunesAckedMsgFromOutboundQueueOnReceipt() {
        val now = 1797064800L
        val nodeA = RelayEngine(idA, OrgKeyStore(), { now })
        val nodeB = RelayEngine(idB, OrgKeyStore(), { now })
        val nodeC = RelayEngine(idC, OrgKeyStore(), { now })

        val msg = nodeA.originateMessage(idC, "ping", needsReceipt = true, nowSec = now)
        val relayed = (nodeB.onReceiveRaw(FrameCodec.encode(msg), now) as ReceiveOutcome.Relay).relayedFrame
        assertEquals(1, nodeB.outboundQueueSize(now))

        val delivered = nodeC.onReceiveRaw(FrameCodec.encode(relayed), now) as ReceiveOutcome.Deliver
        val receipt = delivered.emittedReceipt!!

        // When B relays C's RECEIPT back to A, B MUST prune the acked MSG from B's outbound queue
        val relayReceipt = nodeB.onReceiveRaw(FrameCodec.encode(receipt), now)
        assertTrue(relayReceipt is ReceiveOutcome.Relay)
        val queuedAtB = nodeB.eligibleFramesFor(idA, now)
        assertEquals("Only RECEIPT should remain queued at B, MSG pruned", 1, queuedAtB.size)
        assertEquals(FrameType.RECEIPT, queuedAtB[0].frame.type)
    }

    @Test
    fun gate1F106Max512ByteFrameChunksAtMtu23Mtu185Mtu517() {
        val maxFrame = ByteArray(BleSpec.MAX_FRAME_SIZE) { (it and 0xFF).toByte() }
        for ((mtu, expectedChunks) in listOf(23 to 32, 185 to 3, 517 to 2)) {
            val w = BleSpec.usableWriteSize(mtu)
            val chunks = ChunkCodec.splitFrame(maxFrame, frameSeq = 42, usableWriteSize = w)
            assertEquals("MTU $mtu chunk count", expectedChunks, chunks.size)
            assertTrue("MTU $mtu max chunk <= 512", chunks.all { it.size <= 512 && it.size <= w })
            val rx = ChunkReassembler()
            var out: ByteArray? = null
            for (c in chunks) {
                val r = rx.onChunk("m-$mtu", c)
                if (r is ReassemblyResult.Complete) out = r.frameBytes
            }
            assertArrayEquals("MTU $mtu byte-exact reassembly", maxFrame, out)
        }
    }

    @Test
    fun gate1F108AndF110SelfLoopPreventionAndDirectPriority() {
        val now = 1797064800L
        val idD = Bytes8.fromHex("d4d4d4d4d4d4d4d4")
        val nodeB = RelayEngine(idB, OrgKeyStore(), { now })

        // Frame whose Hop Trace already contains B MUST NOT be relayed by B
        val loopFrame = LinkUpFrame(
            type = FrameType.MSG,
            hopCount = 1,
            maxHops = 2,
            msgId = Bytes8.fromHex("aa01020304050607"),
            createdAt = now,
            ttlSec = 3600,
            srcId = idA,
            dstId = idC,
            hopTrace = listOf(idB),
            payload = "loop".toByteArray(),
        )
        assertTrue(nodeB.onReceiveRaw(FrameCodec.encode(loopFrame), now) is ReceiveOutcome.Drop)
        assertEquals(0, nodeB.outboundQueueSize(now))

        // Direct dst_id == P frame MUST be ordered before relay frames
        val relayMsg = LinkUpFrame(
            type = FrameType.MSG,
            hopCount = 0,
            maxHops = 2,
            msgId = Bytes8.fromHex("bb01020304050607"),
            createdAt = now,
            ttlSec = 3600,
            srcId = idA,
            dstId = idD,
            payload = "for D".toByteArray(),
        )
        nodeB.onReceiveRaw(FrameCodec.encode(relayMsg), now)
        val directMsg = nodeB.originateMessage(idC, "direct for C", nowSec = now)
        val orderedForC = nodeB.eligibleFramesFor(idC, now)
        assertEquals(2, orderedForC.size)
        assertEquals("Direct dst_id == C must come first", directMsg.msgId, orderedForC[0].msgId)
    }

    @Test
    fun gate1F201F202Utf8CodePointTruncationAndQrEdgeCases() {
        // Multi-byte UTF-8 truncation <= 32 B without splitting multi-byte char
        val multi = "Ana \u0218tefan \uD83C\uDFB5\uD83C\uDFB5\uD83C\uDFB5\uD83C\uDFB5\uD83C\uDFB5\uD83C\uDFB5\uD83C\uDFB5"
        val trunc = IdentityCodec.truncateUtf8AtCodePoint(multi, 32)
        val truncBytes = trunc.toByteArray(Charsets.UTF_8)
        assertTrue(truncBytes.size in 1..32)
        val decoded = IdentityCodec.decode(IdentityCodec.encode(idA, multi))
        assertNotNull(decoded)
        assertEquals(trunc, decoded!!.displayName)

        // QR multi-byte UTF-8 + strict RFC 3986 (reject raw '+'/space; accept %2B/%20) + uppercase hex rejection
        val uri = QrPayloadCodec.encodeFriendPair(idB, "Ana \u0218tefan")
        val parsed = QrPayloadCodec.parse(uri) as QrParseResult.Ok
        assertEquals(QrPayload.FriendPair(idB, "Ana \u0218tefan"), parsed.payload)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=A+B") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=A B") is QrParseResult.Error)
        val plusEncoded = QrPayloadCodec.parse("linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=A%2BB") as QrParseResult.Ok
        assertEquals("A+B", (plusEncoded.payload as QrPayload.FriendPair).displayName)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=B2B2B2B2B2B2B2B2&n=Bob") is QrParseResult.Error)
    }

    @Test
    fun gate1F402F405F502F503StageUpdate512BoundaryClockSkewAndPrecedence() {
        val now = 1797064800L
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Org")))
        val orgNode = RelayEngine(idA, keys, { now })
        val rx = RelayEngine(idC, keys, { now })

        // Exact 392-byte JSON body -> payload_len = 394 -> hop 2 total = 38 + 16 + 394 + 64 = 512 B!
        val prefix = """{"stage":"Main","act":"Band","pad":""""
        val suffix = """"}"""
        val padLen = 392 - prefix.length - suffix.length
        val json392 = prefix + "x".repeat(padLen) + suffix
        assertEquals(392, json392.toByteArray(Charsets.UTF_8).size)

        val bcast0 = orgNode.originateSignedBroadcast(1, testSeed, BcastKind.STAGE_UPDATE, json392, nowSec = now)
        val bcast1 = FrameCodec.withRelayHop(bcast0, idB)
        val bcast2 = FrameCodec.withRelayHop(bcast1, Bytes8.fromHex("d4d4d4d4d4d4d4d4"))
        val raw512 = FrameCodec.encode(bcast2)
        assertEquals(512, raw512.size)
        val out = rx.onReceiveRaw(raw512, now)
        assertTrue(out is ReceiveOutcome.Deliver)
        assertEquals("Band", rx.stageUpdates()["Main"]?.act)

        // Clock skew inclusive boundary +300 accepted; +301 dropped
        val skewOk = orgNode.originateSignedBroadcast(
            1, testSeed, BcastKind.STAGE_UPDATE,
            """{"stage":"Main","act":"Newer","weather":"clear"}""",
            nowSec = now + 300L,
            msgId = Bytes8.fromHex("cc00000000000001"),
        )
        assertTrue(rx.onReceiveRaw(FrameCodec.encode(skewOk), now) is ReceiveOutcome.DeliverAndRelay)
        assertEquals("Newer", rx.stageUpdates()["Main"]?.act)

        // Older created_at MUST NOT regress Main stage
        val older = orgNode.originateSignedBroadcast(
            1, testSeed, BcastKind.STAGE_UPDATE,
            """{"stage":"Main","act":"Older"}""",
            nowSec = now - 60L,
            msgId = Bytes8.fromHex("cc00000000000002"),
        )
        assertTrue(rx.onReceiveRaw(FrameCodec.encode(older), now) is ReceiveOutcome.DeliverAndRelay)
        assertEquals("Newer", rx.stageUpdates()["Main"]?.act)

        // Minimal stage update isolates Forest from Main
        val forest = orgNode.originateSignedBroadcast(
            1, testSeed, BcastKind.STAGE_UPDATE,
            """{"stage":"Forest","act":"DJ Nova"}""",
            nowSec = now,
            msgId = Bytes8.fromHex("cc00000000000003"),
        )
        assertTrue(rx.onReceiveRaw(FrameCodec.encode(forest), now) is ReceiveOutcome.DeliverAndRelay)
        assertEquals("DJ Nova", rx.stageUpdates()["Forest"]?.act)
        assertEquals("Newer", rx.stageUpdates()["Main"]?.act)
    }

    @Test
    fun gate1Neg18ToNeg22LinkHeaderAndRelayTamperingGuards() {
        val now = 1797064800L
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Org")))
        val rx = RelayEngine(idC, keys, { now })

        // NEG-18 + NEG-19: chunk < 5 B and chunk_count mismatch leave reassembler healthy for next seq
        val reasm = ChunkReassembler()
        assertTrue(reasm.onChunk("c", ByteArray(0)) is ReassemblyResult.Discarded)
        assertTrue(reasm.onChunk("c", ByteArray(3)) is ReassemblyResult.Discarded)
        assertTrue(reasm.onChunk("c", ByteArray(4)) is ReassemblyResult.Discarded)
        assertEquals(ReassemblyResult.Pending, reasm.onChunk("c", byteArrayOf(0, 5, 0, 2, 0x11)))
        assertTrue(reasm.onChunk("c", byteArrayOf(0, 5, 1, 3, 0x22)) is ReassemblyResult.Discarded)
        val okChunk = reasm.onChunk("c", byteArrayOf(0, 6, 0, 1, 0x41, 0x42))
        assertTrue(okChunk is ReassemblyResult.Complete)

        // NEG-20: zero/broadcast src_id, zero dst_id
        val base = "01010100020001020304050607086b1d08600e10a1a1a1a1a1a1a1a1c3c3c3c3c3c3c3c3000468692043".hexToBytes()
        val zeroSrc = base.copyOf().apply { fill(0x00, 20, 28) }
        val ffSrc = base.copyOf().apply { fill(0xFF.toByte(), 20, 28) }
        val zeroDst = base.copyOf().apply { fill(0x00, 28, 36) }
        assertEquals("drop:source", rx.onReceiveRaw(zeroSrc, now).wireLabel)
        assertEquals("drop:source", rx.onReceiveRaw(ffSrc, now).wireLabel)
        assertEquals("drop:destination", rx.onReceiveRaw(zeroDst, now).wireLabel)

        // NEG-21: unknown type (0x08 in SPEC v1.3, since 0x04..0x07 are LOC/FRIEND_*), empty MSG, bad RECEIPT len
        val badType = base.copyOf().apply { this[1] = 0x08 }
        val emptyMsg = base.copyOfRange(0, 38).apply { this[36] = 0; this[37] = 0 }
        val badReceipt = "01020000020011121314151617186b1d08650e10c3c3c3c3c3c3c3c3a1a1a1a1a1a1a1a1000701020304050607".hexToBytes()
        assertEquals("drop:type", rx.onReceiveRaw(badType, now).wireLabel)
        assertEquals("drop:payload_len", rx.onReceiveRaw(emptyMsg, now).wireLabel)
        assertEquals("drop:payload_len", rx.onReceiveRaw(badReceipt, now).wireLabel)

        // NEG-22: malicious relay tampers ttl_sec on valid hop-1 BCAST -> Ed25519 fails
        val orgNode = RelayEngine(idA, keys, { now })
        val b0 = orgNode.originateSignedBroadcast(1, testSeed, BcastKind.ALERT, "Stage open", nowSec = now)
        val b1Raw = FrameCodec.encode(FrameCodec.withRelayHop(b0, idB))
        b1Raw[19] = (b1Raw[19].toInt() xor 0x01).toByte() // flip 1 bit in ttl_sec
        assertEquals("drop:bad_signature", rx.onReceiveRaw(b1Raw, now).wireLabel)
    }
}
