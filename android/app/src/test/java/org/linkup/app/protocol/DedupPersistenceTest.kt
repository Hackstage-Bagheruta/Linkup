package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

/**
 * Verifies task 7a8ff63f: §6.1 dedup seen-set persistence across Android app restarts
 * (bounded cap 4096, TTL expiry pruning, bad-signature isolation, corrupt-file recovery).
 */
class DedupPersistenceTest {

    private val idA = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val idB = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val idC = Bytes8.fromHex("c3c3c3c3c3c3c3c3")
    private val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
    private val testPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a".hexToBytes()

    private fun tempStoreFile(): File {
        val dir = Files.createTempDirectory("linkup-dedup-test").toFile()
        dir.deleteOnExit()
        return File(dir, "relay/seen_dedup_v1.dat")
    }

    @Test
    fun restartDropsAlreadyDeliveredMessageReceiptAndBroadcast() {
        val now = 1797075000L
        val storeFile = tempStoreFile()
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Festival Org")))

        val sender = RelayEngine(idA, keys, clockSec = { now })
        val msg = sender.originateMessage(idC, "See you at Main Stage", needsReceipt = true, nowSec = now)
        val msgRaw = FrameCodec.encode(msg)
        val bcast = sender.originateSignedBroadcast(1, testSeed, BcastKind.ALERT, "Gate open", nowSec = now)
        val bcastRaw = FrameCodec.encode(bcast)

        // Session 1 on node C delivers MSG (emits RECEIPT) + verified BCAST
        var deliveries1 = 0
        var bcasts1 = 0
        val engine1 = RelayEngine(
            ownUserId = idC,
            orgKeyStore = keys,
            clockSec = { now },
            seenPersistence = FileSeenSetStore(storeFile),
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) { deliveries1++ }
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) { bcasts1++ }
            },
        )
        val resMsg1 = engine1.onReceiveRaw(msgRaw, now) as ReceiveOutcome.Deliver
        val receiptRaw = FrameCodec.encode(resMsg1.emittedReceipt!!)
        assertTrue(engine1.onReceiveRaw(bcastRaw, now) is ReceiveOutcome.DeliverAndRelay)
        assertEquals(1, deliveries1)
        assertEquals(1, bcasts1)
        assertTrue("Dedup file must exist on disk after delivery", storeFile.exists())

        // Session 2 (simulated app kill + relaunch before BLE starts): fresh RelayEngine on same file
        var deliveries2 = 0
        var bcasts2 = 0
        val engine2 = RelayEngine(
            ownUserId = idC,
            orgKeyStore = keys,
            clockSec = { now + 60L },
            seenPersistence = FileSeenSetStore(storeFile),
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) { deliveries2++ }
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) { bcasts2++ }
            },
        )
        assertEquals("drop:duplicate", engine2.onReceiveRaw(msgRaw, now + 60L).wireLabel)
        assertEquals("drop:duplicate", engine2.onReceiveRaw(bcastRaw, now + 60L).wireLabel)
        assertEquals("drop:duplicate", engine2.onReceiveRaw(receiptRaw, now + 60L).wireLabel)
        assertEquals("Restart MUST NOT re-deliver already-seen MSG", 0, deliveries2)
        assertEquals("Restart MUST NOT re-deliver already-seen BCAST", 0, bcasts2)
    }

    @Test
    fun restartDropsOriginatedMessageEchoAndPrunesExpiredEntries() {
        val now = 1797075000L
        val storeFile = tempStoreFile()
        val keys = OrgKeyStore()

        val engine1 = RelayEngine(idA, keys, clockSec = { now }, seenPersistence = FileSeenSetStore(storeFile))
        val shortMsg = engine1.originateMessage(idB, "short ttl", ttlSec = 60, nowSec = now)
        val longMsg = engine1.originateMessage(idB, "long ttl", ttlSec = 3600, nowSec = now)

        // Advance past shortMsg expiry + 300s clock skew (now + 361), still inside longMsg lifetime
        val afterShortExpiry = now + 60L + BleSpec.CLOCK_SKEW_SEC + 1L
        val engine2 = RelayEngine(
            idA,
            keys,
            clockSec = { afterShortExpiry },
            seenPersistence = FileSeenSetStore(storeFile),
        )
        assertFalse("Expired dedup entry must be pruned on reload", engine2.isSeen(shortMsg.msgId, afterShortExpiry))
        assertTrue("Unexpired dedup entry must survive restart", engine2.isSeen(longMsg.msgId, afterShortExpiry))
        assertEquals("drop:duplicate", engine2.onReceiveRaw(FrameCodec.encode(longMsg), afterShortExpiry).wireLabel)
    }

    @Test
    fun restartEnforcesCap4096AndNeverPersistsBadSignatureBroadcast() {
        val now = 1797075000L
        val storeFile = tempStoreFile()
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Org")))
        val store = FileSeenSetStore(storeFile)

        // Seed 4096 entries + 1 extra; earliest-expiring must be evicted across restart
        val engine1 = RelayEngine(idC, keys, clockSec = { now }, seenPersistence = store)
        val earliest = Bytes8.fromHex("0000000000000001")
        engine1.preseedSeen(listOf(earliest), expiresAtSec = now + 100L)
        val rest = (2..BleSpec.SEEN_SET_CAP).map { i ->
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
        engine1.preseedSeen(rest, expiresAtSec = now + 3600L)
        val extra = Bytes8.fromHex("000000000000fffe")
        engine1.preseedSeen(listOf(extra), expiresAtSec = now + 7200L)

        // Attempt tampered BCAST -> must drop bad_signature and NOT enter persisted dedup set
        val org = RelayEngine(idA, keys, clockSec = { now })
        val bcast = org.originateSignedBroadcast(1, testSeed, BcastKind.ALERT, "Valid", nowSec = now)
        val tampered = FrameCodec.encode(bcast).apply { this[lastIndex] = (this[lastIndex].toInt() xor 0xFF).toByte() }
        assertEquals("drop:bad_signature", engine1.onReceiveRaw(tampered, now).wireLabel)

        val engine2 = RelayEngine(idC, keys, clockSec = { now }, seenPersistence = FileSeenSetStore(storeFile))
        assertEquals(BleSpec.SEEN_SET_CAP, engine2.seenSetSize(now))
        assertFalse("Earliest-expiring entry must remain evicted after restart", engine2.isSeen(earliest, now))
        assertTrue("Latest entry must persist across restart", engine2.isSeen(extra, now))
        assertFalse("Bad-signature msg_id must NOT be persisted", engine2.isSeen(bcast.msgId, now))
    }

    @Test
    fun corruptDedupFileRecoversCleanlyWithoutCrashing() {
        val now = 1797075000L
        val storeFile = tempStoreFile()
        storeFile.parentFile?.mkdirs()
        storeFile.writeText("garbage\nnothex:9999999999\naabbccddeeff0011:notanumber\n0102030405060708:${now + 500}\n")

        val engine = RelayEngine(idA, OrgKeyStore(), clockSec = { now }, seenPersistence = FileSeenSetStore(storeFile))
        assertEquals(1, engine.seenSetSize(now))
        assertTrue(engine.isSeen(Bytes8.fromHex("0102030405060708"), now))
    }
}
