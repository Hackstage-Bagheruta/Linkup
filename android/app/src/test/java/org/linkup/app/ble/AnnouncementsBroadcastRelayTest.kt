package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes

/**
 * Unit tests for LOW-5 (Announcements):
 * - Broadcast-specific relay reaches unpaired peers without a friend filter
 * - Signed organizer ALERT broadcasts verify and deliver once
 * - Bad-signature and expired broadcasts are rejected
 */
class AnnouncementsBroadcastRelayTest {

    private val testSeed1 = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
    private val testPk1 = Ed25519Crypto.publicKeyFromSeed(testSeed1)
    private val orgKey1 = OrganizerKey(keyId = 1, publicKey = testPk1, label = "Demo Organizer")

    @Test
    fun broadcastRelaysToUnpairedPeersWithoutFriendFilter() {
        val orgNodeId = Bytes8.fromHex("1111111111111111")
        val relayNodeId = Bytes8.fromHex("2222222222222222")
        val unpairedStrangerId = Bytes8.fromHex("3333333333333333")
        val nowSec = 1_797_080_000L

        val orgEngine = RelayEngine(
            ownUserId = orgNodeId,
            orgKeyStore = OrgKeyStore(listOf(orgKey1)),
            clockSec = { nowSec },
        )
        val bcast = orgEngine.originateSignedBroadcast(
            keyId = 1,
            seed32 = testSeed1,
            kind = BcastKind.ALERT,
            bodyUtf8 = "Gates open at 18:00!",
            nowSec = nowSec,
        )

        // Relay node has NO paired friends at all, yet BCAST is eligible for unpairedStrangerId
        val delivered = ArrayList<String>()
        val relayEngine = RelayEngine(
            ownUserId = relayNodeId,
            orgKeyStore = OrgKeyStore(listOf(orgKey1)),
            clockSec = { nowSec + 2 },
            listener = object : RelayEventListener {
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                    delivered.add(frame.bcastBodyText ?: "")
                }
            },
        )
        val outcome = relayEngine.onReceiveRaw(FrameCodec.encode(bcast))
        assertTrue(outcome is ReceiveOutcome.DeliverAndRelay)
        assertEquals(listOf("Gates open at 18:00!"), delivered)

        val eligibleForStranger = relayEngine.eligibleFramesFor(unpairedStrangerId, nowSec + 3)
        assertEquals(1, eligibleForStranger.size)
        assertEquals(FrameType.BCAST, eligibleForStranger[0].frame.type)
        assertEquals(1, eligibleForStranger[0].frame.hopCount)
    }

    @Test
    fun rejectsBadSignatureAndExpiredAnnouncements() {
        val orgNodeId = Bytes8.fromHex("1111111111111111")
        val attendeeId = Bytes8.fromHex("4444444444444444")
        val nowSec = 1_797_080_000L

        val orgEngine = RelayEngine(
            ownUserId = orgNodeId,
            orgKeyStore = OrgKeyStore(listOf(orgKey1)),
            clockSec = { nowSec },
        )
        val valid = orgEngine.originateSignedBroadcast(
            keyId = 1,
            seed32 = testSeed1,
            kind = BcastKind.ALERT,
            bodyUtf8 = "Main Stage starts now",
            nowSec = nowSec,
        )
        val rawValid = FrameCodec.encode(valid)

        // Corrupt 1 byte in signature
        val rawBadSig = rawValid.copyOf()
        rawBadSig[rawBadSig.size - 1] = (rawBadSig[rawBadSig.size - 1].toInt() xor 0xFF).toByte()

        val delivered = ArrayList<String>()
        val attendeeEngine = RelayEngine(
            ownUserId = attendeeId,
            orgKeyStore = OrgKeyStore(listOf(orgKey1)),
            clockSec = { nowSec + 5 },
            listener = object : RelayEventListener {
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                    delivered.add(frame.bcastBodyText ?: "")
                }
            },
        )

        val badOutcome = attendeeEngine.onReceiveRaw(rawBadSig)
        assertTrue(badOutcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.BAD_SIGNATURE, (badOutcome as ReceiveOutcome.Drop).reason)
        assertTrue(delivered.isEmpty())

        // Expired frame must also be dropped
        val expiredAttendee = RelayEngine(
            ownUserId = attendeeId,
            orgKeyStore = OrgKeyStore(listOf(orgKey1)),
            clockSec = { nowSec + BleSpec.DEFAULT_BCAST_TTL_SEC + 10 },
        )
        val expOutcome = expiredAttendee.onReceiveRaw(rawValid)
        assertTrue(expOutcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.EXPIRED, (expOutcome as ReceiveOutcome.Drop).reason)
        assertFalse(expiredAttendee.isSeen(valid.msgId, nowSec + BleSpec.DEFAULT_BCAST_TTL_SEC + 10))
    }
}
