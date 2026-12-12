package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.BlePermissions
import org.linkup.app.ble.PeerSessionRegistry
import org.linkup.app.ble.StageWidgetStore
import org.linkup.app.signal.ProximityBucket
import java.io.File

/**
 * Verifies task 8d8abc0c strictness fixes, StageWidgetStore (F3-05, F5-01..F5-03),
 * PeerSessionRegistry Kalman RSSI integration, and decoupled POST_NOTIFICATIONS permissions.
 */
class StrictnessAndWidgetStoreTest {

    private val idA = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
    private val idB = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val idC = Bytes8.fromHex("c3c3c3c3c3c3c3c3")
    private val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
    private val testPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a".hexToBytes()

    @Test
    fun frameCodecRejectsInvalidUtf8InMsgAndBcast() {
        val now = 1797064800L
        val keys = OrgKeyStore(listOf(OrganizerKey(1, testPk, "Test Org")))
        val rx = RelayEngine(idC, keys, { now })

        // Invalid UTF-8 bytes 0xFF 0xFE in MSG payload -> drop:invalid_utf8
        val badMsg = LinkUpFrame(
            type = FrameType.MSG,
            msgId = Bytes8.fromHex("ee00000000000001"),
            createdAt = now,
            ttlSec = 3600,
            srcId = idA,
            dstId = idC,
            payload = byteArrayOf(0xFF.toByte(), 0xFE.toByte(), 0x41),
        )
        assertEquals("drop:invalid_utf8", rx.onReceiveRaw(FrameCodec.encode(badMsg), now).wireLabel)

        // Invalid UTF-8 bytes in BCAST alert body -> drop:invalid_utf8
        val badBcastPayload = byteArrayOf(0x01, 0x01, 0xC3.toByte(), 0x28)
        val orgSrc = Ed25519Crypto.orgSrcId(testPk)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8.fromHex("ee00000000000002"),
            createdAt = now,
            ttlSec = 1800,
            srcId = orgSrc,
            dstId = BleSpec.BROADCAST_ID,
            payload = badBcastPayload,
            signature = ByteArray(64),
        )
        val sig = Ed25519Crypto.sign(testSeed, FrameCodec.signedBytes(unsigned))
        val badBcast = unsigned.copy(signature = sig)
        assertEquals("drop:invalid_utf8", rx.onReceiveRaw(FrameCodec.encode(badBcast), now).wireLabel)
    }

    @Test
    fun qrPayloadCodecRejectsEmptyBlankRawPlusAndWhitespace() {
        val pk = testPk.toLowerHex()
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=%20%20") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A+B") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A B") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A\tB") is QrParseResult.Error)

        val pairEncoded = QrPayloadCodec.parse("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A%20%2B%20B") as QrParseResult.Ok
        assertEquals("A + B", (pairEncoded.payload as QrPayload.FriendPair).displayName)

        assertTrue(QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=%20") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=Main+Org") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=Main Org") is QrParseResult.Error)
        assertTrue(QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=Main\nOrg") is QrParseResult.Error)

        val orgEncoded = QrPayloadCodec.parse("linkup://org?v=1&kid=1&pk=$pk&l=Main%20%2B%20Stage") as QrParseResult.Ok
        assertEquals("Main + Stage", (orgEncoded.payload as QrPayload.OrgKey).label)
    }

    @Test
    fun blePermissionsDecoupleOptionalPostNotificationsFromCoreBle() {
        val coreApi35 = BlePermissions.requiredBlePermissions(35).toSet()
        assertTrue(coreApi35.contains("android.permission.BLUETOOTH_SCAN"))
        assertTrue(coreApi35.contains("android.permission.BLUETOOTH_ADVERTISE"))
        assertTrue(coreApi35.contains("android.permission.BLUETOOTH_CONNECT"))
        assertFalse(
            "POST_NOTIFICATIONS must not be in core BLE permissions (prevents deny loop)",
            coreApi35.contains("android.permission.POST_NOTIFICATIONS"),
        )
    }

    @Test
    fun stageWidgetStoreLoadsSeedMergesCreatedAtAndPreservesHllSideBySide() {
        val seedCandidates = listOf(
            File("../../fixtures/widget-seed.json"),
            File("../fixtures/widget-seed.json"),
            File("fixtures/widget-seed.json"),
        )
        val seedJson = seedCandidates.first { it.exists() }.readText(Charsets.UTF_8)

        val store = StageWidgetStore()
        store.loadSeedJson(seedJson)

        // F5-01: Cold offline seed render
        val initial = store.snapshot()
        assertEquals(2, initial.size)
        assertEquals("Main Stage", initial[0].stage)
        assertEquals("Signal Coast", initial[0].act)
        assertEquals(3, initial[0].organizerCrowd)

        // F3-05: Passive HLL observations stay side-by-side and NEVER overwrite organizerCrowd
        for (i in 0 until 25) {
            store.observePassiveDevice("Main Stage", "aa:bb:cc:dd:00:%02x".format(i))
        }
        val withHll = store.snapshot().first { it.stage == "Main Stage" }
        assertEquals(3, withHll.organizerCrowd)
        assertTrue("Local HLL should reflect passive devices", withHll.localHllCount in 20..30)

        // F5-02: Newer created_at updates stage; older created_at is ignored
        assertTrue(
            store.applySignedStageUpdate(
                StageUpdate("Main Stage", "Band A", next = "Band B", queueMin = 15, crowd = 4, createdAt = 1000L)
            )
        )
        assertFalse(
            store.applySignedStageUpdate(
                StageUpdate("Main Stage", "Old Band", createdAt = 900L)
            )
        )
        val afterUpdate = store.snapshot().first { it.stage == "Main Stage" }
        assertEquals("Band A", afterUpdate.act)
        assertEquals(4, afterUpdate.organizerCrowd)
        assertTrue(afterUpdate.localHllCount in 20..30)

        // F5-03: New stage with omitted optional fields isolates Main Stage
        assertTrue(store.applySignedStageUpdate(StageUpdate("Forest", "DJ Nova", createdAt = 1005L)))
        val forest = store.snapshot().first { it.stage == "Forest" }
        assertEquals("DJ Nova", forest.act)
        assertEquals("Band A", store.snapshot().first { it.stage == "Main Stage" }.act)
    }

    @Test
    fun peerSessionRegistryAppliesKalmanFilterToPeerRssi() {
        var nowMs = 1_000L
        val reg = PeerSessionRegistry(clockMs = { nowMs })
        reg.onIdentityResolved("AA:BB:CC:DD:EE:01", PeerIdentity(idB, "Bob"), rssi = -59)
        // Feed noisy readings + one severe -95 dBm spike
        for (rssi in listOf(-60, -58, -61, -95, -59, -58)) {
            nowMs += 1_000L
            reg.onScanSeen("AA:BB:CC:DD:EE:01", rssi)
        }
        val snap = reg.snapshots().single()
        assertTrue("Kalman must damp -95 dBm spike: filtered=${snap.filteredRssiDbm}", snap.filteredRssiDbm > -70.0)
        assertTrue(snap.proximity == ProximityBucket.IMMEDIATE || snap.proximity == ProximityBucket.NEAR)
    }
}
