package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * TE-1 Android (5f32076a): 1:1 port of iOS `RelayPolicyTests.swift`.
 * Covers pure policy rules, `RelayEngine` hooks, LOG-v1 relay counters, and the 40-phone
 * dense-crowd replay of `core/relay/sim.mjs` (preset `te1_l2_nothrottle`).
 */
class RelayPolicyTest {
    private val now: Long = 1_797_064_800L

    private fun id(n: Int): Bytes8 = Bytes8(
        byteArrayOf(
            (0x10 + (n % 200)).toByte(),
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
            (n % 256).toByte(),
        )
    )

    private fun msgId(n: Int): Bytes8 {
        val value = n.toLong() + 0x0100_0000_0000_0000L
        val buf = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN).putLong(value)
        return Bytes8(buf.array())
    }

    private fun makeEngine(
        ownId: Bytes8,
        policy: RelayPolicy = RelayPolicy.TE1,
        density: Int = 0,
    ): RelayEngine {
        val engine = RelayEngine(
            ownUserId = ownId,
            orgKeyStore = OrgKeyStore(),
            clockSec = { now },
            policy = policy,
        )
        engine.setLocalDensity(density)
        return engine
    }

    private fun msg(
        n: Int,
        src: Bytes8,
        dst: Bytes8,
        hop: Int = 0,
        trace: List<Bytes8> = emptyList(),
        createdAt: Long = now,
    ): LinkUpFrame = LinkUpFrame(
        type = FrameType.MSG,
        flags = BleSpec.FLAG_NEEDS_RECEIPT,
        hopCount = hop,
        maxHops = 2,
        msgId = msgId(n),
        createdAt = createdAt,
        ttlSec = 3600,
        srcId = src,
        dstId = dst,
        hopTrace = trace,
        payload = "hi $n".toByteArray(Charsets.UTF_8),
        signature = null,
    )

    private fun stageUpdate(
        n: Int,
        src: Bytes8,
        stage: String,
        createdAt: Long,
    ): LinkUpFrame {
        val body = """{"stage":"$stage","act":"Act $n"}""".toByteArray(Charsets.UTF_8)
        val payload = byteArrayOf(0x01, BleSpec.BCAST_KIND_STAGE_UPDATE) + body
        return LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = 2,
            msgId = msgId(9000 + n),
            createdAt = createdAt,
            ttlSec = 1800,
            srcId = src,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE) { 0xAB.toByte() },
        )
    }

    // --- Pure rules (mirror core/relay/policies.mjs) ---

    @Test
    fun copyBudgetAndBcastFanoutMatchTheSimulator() {
        val budget = RelayPolicy.CopyBudget()
        assertEquals(
            listOf(4, 4, 4, 3, 3, 2, 2),
            listOf(0, 10, 20, 30, 40, 50, 200).map { RelayPolicy.copyBudget(it, budget) },
        )
        assertEquals(2, RelayPolicy.bcastFanout(1))
        assertEquals(6, RelayPolicy.bcastFanout(50))
        assertEquals(8, RelayPolicy.bcastFanout(200))
    }

    @Test
    fun presetsAndFlags() {
        val prefs = HashMap<String, Boolean>()
        val lookup: (String, Boolean) -> Boolean = { key, def -> prefs[key] ?: def }

        assertEquals("TE-1 is off by default", RelayPolicy.BASELINE, RelayPolicy.fromFlagLookup(lookup))
        assertTrue(RelayPolicy.BASELINE.isBaseline)
        assertFalse(RelayPolicy.BASELINE.enabled)

        prefs[RelayPolicy.ENABLED_PREFS_KEY] = true
        val te1 = RelayPolicy.fromFlagLookup(lookup)
        assertEquals(RelayPolicy.TE1, te1)
        assertEquals(2, te1.dupSuppressC)
        assertEquals(4, te1.bcastDupSuppressC)
        assertEquals(RelayPolicy.CopyBudget(lowDensity = 10, lowL = 4, highDensity = 50, highL = 2), te1.copyBudget)
        assertEquals(16, te1.perSourceCap)
        assertEquals(-88, te1.rssiFloorDbm)
        assertEquals(1, te1.explorationSlots)
        assertNull("identity throttle is a separate flag, default off", te1.identityThrottle)

        prefs[RelayPolicy.IDENTITY_THROTTLE_PREFS_KEY] = true
        val withThrottle = RelayPolicy.fromFlagLookup(lookup)
        assertEquals("te1_l2", withThrottle.name)
        assertEquals(RelayPolicy.IdentityThrottle(density = 30, minIntervalSec = 2.5), withThrottle.identityThrottle)
    }

    @Test
    fun mayOfferNeverLimitsOwnFramesOrDstDelivery() {
        val policy = RelayPolicy.TE1
        val a = id(1)
        val b = id(2)
        val c = id(3)
        val frame = msg(1, src = a, dst = b, hop = 1, trace = listOf(id(9)))

        // Over every limit, but own or to the dst: always offered.
        assertTrue(policy.mayOffer(frame, isOwn = true, toPeerId = c, dupCount = 9, nonDstSends = 9, density = 200))
        assertTrue(policy.mayOffer(frame, isOwn = false, toPeerId = b, dupCount = 9, nonDstSends = 9, density = 200))

        // Relay copy to a non-dst peer: suppression at C = 2, budget L(200) = 2.
        assertTrue(policy.mayOffer(frame, isOwn = false, toPeerId = c, dupCount = 1, nonDstSends = 1, density = 200))
        assertFalse(policy.mayOffer(frame, isOwn = false, toPeerId = c, dupCount = 2, nonDstSends = 0, density = 200))
        assertFalse(policy.mayOffer(frame, isOwn = false, toPeerId = c, dupCount = 0, nonDstSends = 2, density = 200))
        assertTrue(
            "L = 4 when sparse",
            policy.mayOffer(frame, isOwn = false, toPeerId = c, dupCount = 0, nonDstSends = 3, density = 5),
        )
        assertTrue(
            RelayPolicy.BASELINE.mayOffer(frame, isOwn = false, toPeerId = c, dupCount = 99, nonDstSends = 99, density = 999),
        )
    }

    @Test
    fun relayedBcastIsUnlimitedUntilDenseThenLog2Fanout() {
        val policy = RelayPolicy.TE1
        val bcast = stageUpdate(1, src = id(1), stage = "Main", createdAt = now)
        assertTrue(policy.mayOffer(bcast, isOwn = false, toPeerId = id(5), dupCount = 0, nonDstSends = 40, density = 49))
        assertTrue(policy.mayOffer(bcast, isOwn = false, toPeerId = id(5), dupCount = 0, nonDstSends = 5, density = 50))
        assertFalse(policy.mayOffer(bcast, isOwn = false, toPeerId = id(5), dupCount = 0, nonDstSends = 6, density = 50))
        assertTrue(policy.mayOffer(bcast, isOwn = false, toPeerId = id(5), dupCount = 3, nonDstSends = 0, density = 5))
        assertFalse(
            "BCAST C = 4",
            policy.mayOffer(bcast, isOwn = false, toPeerId = id(5), dupCount = 4, nonDstSends = 0, density = 5),
        )
    }

    @Test
    fun supersedeKeyOnlyForStageUpdatesAndHeatmap() {
        val src = id(1)
        assertEquals(
            "stage|${src.toHex()}|Main",
            RelayPolicy.supersedeKey(stageUpdate(1, src = src, stage = "Main", createdAt = now)),
        )
        val alert = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = 2,
            msgId = msgId(77),
            createdAt = now,
            ttlSec = 600,
            srcId = src,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = byteArrayOf(0x01, BleSpec.BCAST_KIND_ALERT) + "Gate B closed".toByteArray(Charsets.UTF_8),
            signature = ByteArray(BleSpec.SIGNATURE_SIZE) { 0xAB.toByte() },
        )
        assertNull("ALERT is never superseded", RelayPolicy.supersedeKey(alert))

        val heatmap = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = 2,
            msgId = msgId(78),
            createdAt = now,
            ttlSec = 300,
            srcId = src,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = byteArrayOf(0x01, RelayPolicy.BCAST_KIND_HEATMAP_CODE) + ByteArray(9),
            signature = ByteArray(BleSpec.SIGNATURE_SIZE) { 0xAB.toByte() },
        )
        assertEquals(
            "HEATMAP: one global snapshot per signer",
            "heatmap|${src.toHex()}",
            RelayPolicy.supersedeKey(heatmap),
        )

        for (kind in listOf(BcastKind.REPORT, BcastKind.VOTE, BcastKind.RESOLVE)) {
            val report = LinkUpFrame(
                type = FrameType.BCAST,
                flags = 0x00,
                hopCount = 0,
                maxHops = 2,
                msgId = msgId(79),
                createdAt = now,
                ttlSec = 600,
                srcId = src,
                dstId = BleSpec.BROADCAST_ID,
                hopTrace = emptyList(),
                payload = byteArrayOf(0x00, kind.code) + ByteArray(20) { 1 },
                signature = ByteArray(BleSpec.SIGNATURE_SIZE) { 0xAB.toByte() },
            )
            assertNull("LOW-6 kinds are never superseded", RelayPolicy.supersedeKey(report))
        }
        assertNull(RelayPolicy.supersedeKey(msg(1, src = src, dst = id(2))))
    }

    // --- RelayEngine hooks ---

    @Test
    fun duplicateSuppressionStopsNonDstOffersButKeepsDst() {
        val me = id(1)
        val src = id(2)
        val dst = id(3)
        val other = id(4)
        val engine = makeEngine(me, density = 5)
        val raw = FrameCodec.encode(msg(1, src = src, dst = dst))

        assertTrue(engine.onReceiveRaw(raw, now) is ReceiveOutcome.Relay)
        assertEquals(1, engine.eligibleFramesFor(other, now).size)

        val dup1 = engine.onReceiveRaw(raw, now) as ReceiveOutcome.Drop
        assertEquals(DropReason.DUPLICATE, dup1.reason)
        assertEquals(1, dup1.detail["dup_count"])
        assertEquals(true, dup1.detail["queued"])
        assertEquals("one duplicate is below C = 2", 1, engine.eligibleFramesFor(other, now).size)

        val dup2 = engine.onReceiveRaw(raw, now) as ReceiveOutcome.Drop
        assertEquals(2, dup2.detail["dup_count"])
        assertTrue("C = 2 duplicates: dst only", engine.eligibleFramesFor(other, now).isEmpty())
        assertEquals(1, engine.eligibleFramesFor(dst, now).size)
        assertEquals(2, engine.queuedFramesSnapshot().first().dupCount)
        assertEquals(2, engine.statsSnapshot().rxDup)
    }

    @Test
    fun copyBudgetShrinksWithDensity() {
        val me = id(1)
        val src = id(2)
        val dst = id(3)
        for ((density, expectedCopies) in listOf(5 to 4, 60 to 2)) {
            val engine = makeEngine(me, density = density)
            engine.onReceiveRaw(FrameCodec.encode(msg(1, src = src, dst = dst)), now)
            var copies = 0
            for (peer in 10 until 20) {
                val peerId = id(peer)
                val frame = engine.eligibleFramesFor(peerId, now).firstOrNull() ?: continue
                engine.markSentTo(frame.msgId, peerId)
                copies += 1
            }
            assertEquals("density $density", expectedCopies, copies)
            assertEquals("dst still gets it", 1, engine.eligibleFramesFor(dst, now).size)
        }
    }

    @Test
    fun ownFramesAreNeverBudgetLimited() {
        val me = id(1)
        val engine = makeEngine(me, density = 200)
        engine.originateFrame(msg(1, src = me, dst = id(2)), now)
        for (peer in 10 until 30) {
            val frames = engine.eligibleFramesFor(id(peer), now)
            assertEquals(1, frames.size)
            engine.markSentTo(frames[0].msgId, id(peer))
        }
    }

    @Test
    fun baselineQueueIsUnchanged() {
        val me = id(1)
        val src = id(2)
        val dst = id(3)
        val engine = makeEngine(me, policy = RelayPolicy.BASELINE, density = 200)
        val raw = FrameCodec.encode(msg(1, src = src, dst = dst))
        engine.onReceiveRaw(raw, now)
        repeat(5) { engine.onReceiveRaw(raw, now) }
        for (peer in 10 until 30) {
            val frames = engine.eligibleFramesFor(id(peer), now)
            assertEquals("baseline floods to every peer", 1, frames.size)
            engine.markSentTo(frames[0].msgId, id(peer))
        }
    }

    @Test
    fun newerStageUpdateSupersedesOlderAndOlderIsRefused() {
        val organizer = id(1)
        val engine = makeEngine(organizer)
        engine.originateFrame(stageUpdate(1, src = organizer, stage = "Main", createdAt = now), now)
        engine.originateFrame(stageUpdate(2, src = organizer, stage = "Arena", createdAt = now), now)
        engine.originateFrame(stageUpdate(3, src = organizer, stage = "Main", createdAt = now + 60), now + 60)
        assertEquals(setOf(msgId(9002), msgId(9003)), engine.queuedFramesSnapshot().map { it.msgId }.toSet())

        engine.originateFrame(stageUpdate(4, src = organizer, stage = "Main", createdAt = now + 30), now + 61)
        assertFalse(
            "an older update is not queued",
            engine.queuedFramesSnapshot().any { it.msgId == msgId(9004) },
        )
        val stats = engine.statsSnapshot()
        assertEquals(1, stats.policyDropped)
        assertEquals(1, stats.policyRefused)

        val baseline = makeEngine(organizer, policy = RelayPolicy.BASELINE)
        baseline.originateFrame(stageUpdate(1, src = organizer, stage = "Main", createdAt = now), now)
        baseline.originateFrame(stageUpdate(3, src = organizer, stage = "Main", createdAt = now + 60), now + 60)
        assertEquals(2, baseline.outboundQueueSize(now + 60))
    }

    @Test
    fun perSourceCapKeepsSixteenRelayCopiesPerSource() {
        val me = id(1)
        val chatty = id(2)
        val engine = makeEngine(me)
        for (n in 0 until 20) {
            val raw = FrameCodec.encode(msg(n, src = chatty, dst = id(50 + n), createdAt = now + n))
            engine.onReceiveRaw(raw, now + n)
        }
        engine.onReceiveRaw(FrameCodec.encode(msg(100, src = id(3), dst = id(4))), now)
        val fromChatty = engine.queuedFramesSnapshot().filter { it.frame.srcId == chatty }
        assertEquals(16, fromChatty.size)
        assertEquals(1, engine.queuedFramesSnapshot().count { it.frame.srcId == id(3) })
        assertEquals(
            "the soonest-expiring copies made room",
            (4 until 20).map(::msgId).toSet(),
            fromChatty.map { it.msgId }.toSet(),
        )
    }

    @Test
    fun fullQueueNeverEvictsOwnFramesForRelayedOnes() {
        val me = id(1)
        val te1 = makeEngine(me)
        val baseline = makeEngine(me, policy = RelayPolicy.BASELINE)
        for (engine in listOf(te1, baseline)) {
            for (n in 0 until BleSpec.OUTBOUND_QUEUE_CAP) {
                engine.originateFrame(msg(n, src = me, dst = id(2 + n % 50), createdAt = now), now)
            }
            // A relayed frame expiring later than every own frame.
            val raw = FrameCodec.encode(msg(999, src = id(80), dst = id(81), createdAt = now + 100))
            engine.onReceiveRaw(raw, now + 100)
        }
        assertEquals(BleSpec.OUTBOUND_QUEUE_CAP, te1.queuedFramesSnapshot().count { it.isOwn })
        assertEquals(1, te1.statsSnapshot().policyRefused)
        assertEquals(0, te1.statsSnapshot().evictedOwn)
        assertEquals(
            "baseline evicts the soonest expiry",
            BleSpec.OUTBOUND_QUEUE_CAP - 1,
            baseline.queuedFramesSnapshot().count { it.isOwn },
        )
        assertEquals(1, baseline.statsSnapshot().evictedOwn)
    }

    @Test
    fun classEvictionPrefersOtherRelayedOverDstWaitingCopies() {
        val me = id(1)
        val engine = makeEngine(me)
        // 254 own frames, then one hop-2 copy waiting for its dst (class 1) and one hop-1 relay copy (class 0).
        for (n in 0 until (BleSpec.OUTBOUND_QUEUE_CAP - 2)) {
            engine.originateFrame(msg(n, src = me, dst = id(2 + n % 50)), now)
        }
        engine.onReceiveRaw(
            FrameCodec.encode(msg(500, src = id(60), dst = id(61), hop = 1, trace = listOf(id(62)), createdAt = now - 100)),
            now,
        )
        engine.onReceiveRaw(
            FrameCodec.encode(msg(501, src = id(70), dst = id(71))),
            now,
        )
        assertEquals(BleSpec.OUTBOUND_QUEUE_CAP, engine.outboundQueueSize(now))

        engine.onReceiveRaw(
            FrameCodec.encode(msg(502, src = id(72), dst = id(73))),
            now,
        )
        val ids = engine.queuedFramesSnapshot().map { it.msgId }.toSet()
        assertTrue("the dst-waiting copy outranks a plain relay copy", ids.contains(msgId(500)))
        assertFalse(ids.contains(msgId(501)))
        assertTrue(ids.contains(msgId(502)))
        assertEquals(1, engine.statsSnapshot().evictedRelayed)
    }

    @Test
    fun txDoneDetailAndReceiptRtt() {
        val me = id(1)
        val friend = id(2)
        val engine = makeEngine(me)
        val frame = engine.originateMessage(dstUserId = friend, text = "hello", nowSec = now)
        engine.markSentTo(frame.msgId, id(5))

        val detail = engine.txDoneDetail(frame.msgId, now + 2)
        assertEquals(1, detail["sent_count"])
        assertEquals(true, detail["own"])
        assertEquals(2000L, detail["q_age_ms"])

        val receipt = LinkUpFrame(
            type = FrameType.RECEIPT,
            flags = 0x00,
            hopCount = 0,
            maxHops = 2,
            msgId = msgId(4242),
            createdAt = now + 7,
            ttlSec = 3600,
            srcId = friend,
            dstId = me,
            hopTrace = emptyList(),
            payload = frame.msgId.bytes,
            signature = null,
        )
        val outcome = engine.onReceiveRaw(FrameCodec.encode(receipt), now + 7) as ReceiveOutcome.Deliver
        assertEquals(7000L, outcome.receiptRttMs)
        assertEquals(0, engine.outboundQueueSize(now + 7))
        assertEquals(1, engine.statsSnapshot().receiptPurges)
    }

    // --- TE-0 dense-crowd replay ---

    private data class ReplayResult(val delivered: Int, val transfers: Int, val ownEvicted: Int)

    private fun replayDenseCrowd(policy: RelayPolicy, phones: Int, rounds: Int): ReplayResult {
        val ids = (0 until phones).map(::id)
        val engines = ids.map { makeEngine(it, policy = policy, density = phones - 1) }
        for (i in 0 until phones) {
            engines[i].originateFrame(msg(i, src = ids[i], dst = ids[(i + 7) % phones]), now)
        }
        val rng = SplitMix64(42uL)
        val delivered = HashSet<Bytes8>()
        var transfers = 0
        for (round in 0 until rounds) {
            val t = now + round.toLong()
            for (i in 0 until phones) {
                val peers = HashSet<Int>()
                while (peers.size < 4) {
                    val p = (rng.next() % phones.toULong()).toInt()
                    if (p != i) peers.add(p)
                }
                for (p in peers.sorted()) {
                    for (entry in engines[i].eligibleFramesFor(ids[p], t)) {
                        transfers += 1
                        val outcome = engines[p].onReceiveRaw(entry.encodedBytes, t)
                        engines[i].markSentTo(entry.msgId, ids[p])
                        val got = when (outcome) {
                            is ReceiveOutcome.Deliver -> outcome.frame
                            is ReceiveOutcome.DeliverAndRelay -> outcome.deliveredFrame
                            else -> null
                        }
                        if (got != null && got.type == FrameType.MSG && got.dstId == ids[p]) {
                            delivered.add(got.msgId)
                        }
                    }
                }
            }
        }
        val ownEvicted = engines.sumOf { it.statsSnapshot().evictedOwn }
        return ReplayResult(delivered.size, transfers, ownEvicted)
    }

    @Test
    fun denseCrowdReplayCutsTransfersWithoutLosingDelivery() {
        val phones = 40
        val baseline = replayDenseCrowd(RelayPolicy.BASELINE, phones = phones, rounds = 30)
        val te1 = replayDenseCrowd(RelayPolicy.TE1, phones = phones, rounds = 30)
        assertEquals(phones, baseline.delivered)
        assertEquals("TE-1 keeps delivery", phones, te1.delivered)
        assertTrue(
            "TE-1 at least halves transfers (te1=${te1.transfers}, baseline=${baseline.transfers})",
            te1.transfers.toDouble() < 0.5 * baseline.transfers.toDouble(),
        )
        assertEquals(0, te1.ownEvicted)
    }

    /** Deterministic PRNG for the replay (SplitMix64, matching iOS `RelayPolicyTests.swift`). */
    private class SplitMix64(private var state: ULong) {
        fun next(): ULong {
            state += 0x9E37_79B9_7F4A_7C15uL
            var z = state
            z = (z xor (z shr 30)) * 0xBF58_476D_1CE4_E5B9uL
            z = (z xor (z shr 27)) * 0x94D0_49BB_1331_11EBuL
            return z xor (z shr 31)
        }
    }
}
