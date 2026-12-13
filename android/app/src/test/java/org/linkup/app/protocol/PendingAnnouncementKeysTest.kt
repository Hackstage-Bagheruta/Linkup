package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ANNOUNCE-PENDING-KEYS: an organizer announcement that arrives before the phone has its `key_id` is held, not
 * shown and not forgotten, and is re-verified when the key lands.
 *
 * The engine's *verdict* for such a frame is unchanged — `drop:unknown_key`, which is what
 * `fixtures/ble-v1.json` vector `unknown_key` pins and what iOS still answers from `RelayEngine.receive`, with its
 * own waitlist one layer above. What changed on Android is that the frame is **parked** on the way out instead of
 * forgotten, so every test below asserts three things together: the canonical verdict, a non-empty waitlist, and
 * zero frames on the display path. Every one of them fails on the pre-change engine, where the waitlist did not
 * exist and the announcement was gone. The display assertions are on
 * [RelayEventListener.onBroadcastDelivered], which is the single path into `deliveredBroadcasts` and the
 * notification in `LinkUpBleService`, so "not displayed" means "cannot have been displayed".
 */
class PendingAnnouncementKeysTest {
    private val own = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x11 })
    private val broadcast = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0xFF.toByte() })

    /** Deterministic organizer identity for `key_id 1` (§7.2). */
    private val deskSeed = ByteArray(32) { (it + 7).toByte() }
    private val deskPub = Ed25519Crypto.publicKeyFromSeed(deskSeed)
    private val deskKey = OrganizerKey(1, deskPub, "Desk")

    /** Every frame the engine handed to the display/notification path, in order. */
    private class RecordingListener : RelayEventListener {
        val delivered = ArrayList<LinkUpFrame>()
        val held = ArrayList<Pair<Int, Int>>() // keyId to pendingCount

        override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
            delivered.add(frame)
        }

        override fun onAnnouncementHeld(frame: LinkUpFrame, keyId: Int, pendingCount: Int) {
            held.add(keyId to pendingCount)
        }
    }

    private fun msgId(seed: Int): Bytes8 = Bytes8(ByteArray(BleSpec.ID_SIZE) { (seed + 0x40).toByte() })

    /**
     * A correctly signed ALERT. Built here rather than through `RelayEngine.originateSignedBroadcast` on purpose:
     * this frame is what a *peer* hands over, so it must exist before any engine does.
     */
    private fun signedAlert(
        text: String = "Stage 3 full, use gate B",
        keyId: Int = 1,
        nowSec: Long = 1_000L,
        ttlSec: Int = BleSpec.DEFAULT_BCAST_TTL_SEC,
        id: Bytes8 = msgId(1),
        maxHops: Int = BleSpec.DEFAULT_MAX_HOPS,
        seed: ByteArray = deskSeed,
    ): LinkUpFrame {
        val body = text.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + body.size)
        payload[0] = keyId.toByte()
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(body, 0, payload, 2, body.size)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = maxHops,
            msgId = id,
            createdAt = nowSec,
            ttlSec = ttlSec,
            srcId = Ed25519Crypto.orgSrcId(Ed25519Crypto.publicKeyFromSeed(seed)),
            dstId = broadcast,
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        return unsigned.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned)))
    }

    /** The canonical verdict for a frame whose only defect is an unknown key, plus the wait that now follows it. */
    private fun assertParkedUnverified(
        outcome: ReceiveOutcome,
        engine: RelayEngine,
        heard: RecordingListener,
        nowSec: Long = 1_000L,
    ) {
        assertTrue("the engine verdict is unchanged (drop:unknown_key), got $outcome",
            outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertTrue("and the frame is now waiting for its key", engine.pendingAnnouncementCount(nowSec) > 0)
        assertEquals("nothing on the display path", 0, heard.delivered.size)
    }

    private fun engine(
        store: OrgKeyStore,
        clock: () -> Long,
        listener: RelayEventListener? = null,
        reverifyOnKeyArrival: Boolean = true,
    ) = RelayEngine(
        ownUserId = own,
        orgKeyStore = store,
        clockSec = clock,
        listener = listener,
        reverifyPendingOnOrgKeyArrival = reverifyOnKeyArrival,
    )

    // --- 1. unknown key_id -> pending and NOT displayed -----------------------------------------------

    @Test
    fun unknownKeyIdParksTheAnnouncementAndDisplaysNothing() {
        val store = OrgKeyStore() // no keys: the phone just walked into range
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)
        val raw = FrameCodec.encode(signedAlert())

        val outcome = engine.onReceiveRaw(raw, 1_000L)

        assertParkedUnverified(outcome, engine, heard)
        assertEquals("one wait recorded for diagnostics", listOf(1 to 1), heard.held)
        assertEquals(1, engine.pendingAnnouncementCount(1_000L))
        assertEquals(raw.toList(), engine.pendingAnnouncementFrames(1_000L).single().rawFrame.toList())
        // Held means not remembered as seen: the copy that verifies later must still be able to deliver.
        assertEquals(0, engine.seenSetSize(1_000L))
        assertEquals("nothing is relayed while it cannot be verified", 0, engine.outboundQueueSize(1_000L))
    }

    // --- 2. addOrgKey -> verified and then displayed exactly once --------------------------------------

    @Test
    fun addingTheKeyVerifiesTheHeldFrameAndDisplaysItExactlyOnce() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)
        val raw = FrameCodec.encode(signedAlert(text = "Gate B closed, use C"))

        assertParkedUnverified(engine.onReceiveRaw(raw, 1_000L), engine, heard)

        // The key arrives (QR import / bundled preload) — this is the only thing that changed.
        assertTrue(store.addOrReplace(deskKey))

        assertEquals("the held announcement is on screen exactly once", 1, heard.delivered.size)
        assertEquals("Gate B closed, use C", heard.delivered.single().bcastBodyText)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
        assertEquals("and it is now remembered as seen", 1, engine.seenSetSize(1_000L))

        // A radio replay of the same announcement after delivery is a plain duplicate, never a second display.
        val replay = engine.onReceiveRaw(raw, 1_000L)
        assertTrue(replay is ReceiveOutcome.Drop)
        assertEquals(DropReason.DUPLICATE, (replay as ReceiveOutcome.Drop).reason)
        assertEquals(1, heard.delivered.size)

        // Re-running the drain by hand cannot double-deliver either.
        assertEquals(0, engine.reverifyPendingAnnouncements(1_000L).delivered)
        assertEquals(1, heard.delivered.size)
    }

    // --- 3. a tampered frame that was pending stays refused after the key lands ------------------------

    @Test
    fun aTamperedHeldFrameIsRefusedNotDeliveredOnceTheKeyArrives() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)

        // Correct src_id and correct key_id 1, but the signature was made by someone who is not key 1.
        val forged = signedAlert(text = "Free drinks, gate A", seed = ByteArray(32) { 0x5A })
        val forgedForDeskId = forged.copy(
            srcId = Ed25519Crypto.orgSrcId(deskPub), // claims to be the desk's key...
            signature = forged.signature, // ...but carries the attacker's signature
        )
        val raw = FrameCodec.encode(forgedForDeskId)

        assertParkedUnverified(
            engine.onReceiveRaw(raw, 1_000L),
            engine,
            heard,
        ) // still only a missing key at this point

        assertTrue(store.addOrReplace(deskKey))

        assertEquals("waiting for a key can only ever end in verification", 0, heard.delivered.size)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
        assertEquals("a refused frame must not enter the dedup set", 0, engine.seenSetSize(1_000L))

        // And the refusal is final for that frame: nothing can resurrect it.
        val drain = engine.reverifyPendingAnnouncements(1_000L)
        assertEquals(0, drain.delivered)
        assertEquals(0, heard.delivered.size)
    }

    @Test
    fun aPendingFrameSignedForAnotherKeyIdIsNotReleasedByAnUnrelatedKey() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)
        val raw = FrameCodec.encode(signedAlert(keyId = 2, id = msgId(2)))

        assertParkedUnverified(engine.onReceiveRaw(raw, 1_000L), engine, heard)

        // key_id 1 arrives; the frame wants key_id 2, so it keeps waiting, untouched.
        assertTrue(store.addOrReplace(deskKey))
        assertEquals(0, heard.delivered.size)
        assertEquals(1, engine.pendingAnnouncementCount(1_000L))
        assertEquals(2, engine.pendingAnnouncementFrames(1_000L).single().keyId)
    }

    // --- 4. the same msg_id over HTTP and BLE still dedupes -------------------------------------------

    @Test
    fun theSameMsgIdOverBothPathsIsOneWaitAndOneDisplay() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)
        val raw = FrameCodec.encode(signedAlert(text = "Desk: gate C reopens at 22:00"))

        // BLE copy (relayed by a peer), then the desk's own HTTP row for the same announcement.
        val ble = engine.onReceiveRaw(raw, 1_000L)
        assertParkedUnverified(ble, engine, heard)
        val http = engine.onReceiveRaw(raw, 1_000L, locallyFetched = true)
        assertParkedUnverified(http, engine, heard)

        assertEquals("the second copy is the same wait, not a second one", 1, engine.pendingAnnouncementCount(1_000L))
        assertEquals("only the first copy is reported as a new wait", 1, heard.held.size)

        assertTrue(store.addOrReplace(deskKey))

        assertEquals("two copies of one msg_id, one display", 1, heard.delivered.size)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))

        // Both paths again after delivery: two duplicate drops, still one display.
        val bleAgain = engine.onReceiveRaw(raw, 1_000L)
        val httpAgain = engine.onReceiveRaw(raw, 1_000L, locallyFetched = true)
        assertEquals(DropReason.DUPLICATE, (bleAgain as ReceiveOutcome.Drop).reason)
        assertEquals(DropReason.DUPLICATE, (httpAgain as ReceiveOutcome.Drop).reason)
        assertEquals(1, heard.delivered.size)
    }

    // --- 5. the waitlist cap evicts the oldest --------------------- -----------------------------------

    @Test
    fun theWaitlistCapEvictsTheOldestAndKeepsTheNewest() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)

        val cap = PendingAnnouncementWaitlist.DEFAULT_CAP
        val ids = (1..cap + 1).map { msgId(it) }
        for (id in ids) {
            val outcome = engine.onReceiveRaw(FrameCodec.encode(signedAlert(id = id)), 1_000L)
            assertTrue(outcome is ReceiveOutcome.Drop)
            assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        }
        assertEquals(0, heard.delivered.size)

        assertEquals("hard cap, no unbounded growth", cap, engine.pendingAnnouncementCount(1_000L))
        val waiting = engine.pendingAnnouncementFrames(1_000L).map { it.msgId }
        assertFalse("the oldest wait is the one that goes", waiting.contains(ids.first()))
        assertEquals("the newest wait is kept", ids.last(), waiting.last())
        assertEquals("order is arrival order, oldest first", ids.drop(1), waiting)
        assertEquals(0, heard.delivered.size)

        // Nothing evicted can ever be displayed: the key arriving releases only what is still held.
        assertTrue(store.addOrReplace(deskKey))
        assertEquals(cap, heard.delivered.size)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
    }

    @Test
    fun theWaitlistCapIsConfigurableAndEvictsInArrivalOrder() {
        val waitlist = PendingAnnouncementWaitlist(clockSec = { 500L }, cap = 2)
        fun held(id: Int) = PendingAnnouncementWaitlist.Held(
            rawFrame = ByteArray(BleSpec.HEADER_SIZE + 1) { 0x01 },
            keyId = 1,
            msgId = msgId(id),
            heldAtSec = 500L,
            expiresAtSec = 5_000L,
            locallyFetched = false,
        )
        assertTrue(waitlist.hold(held(1)))
        assertTrue(waitlist.hold(held(2)))
        assertTrue(waitlist.hold(held(3)))
        assertEquals(2, waitlist.count)
        assertEquals(listOf(msgId(2), msgId(3)), waitlist.frames().map { it.msgId })
    }

    // --- 6. an expired pending frame is dropped, never resurrected ------------------------------------

    @Test
    fun aPendingFrameThatExpiresWhileWaitingIsDroppedNotResurrected() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        var now = 1_000L
        val engine = engine(store, { now }, heard)
        val raw = FrameCodec.encode(signedAlert(ttlSec = 60, nowSec = 1_000L)) // expires at 1_060

        assertParkedUnverified(engine.onReceiveRaw(raw, now), engine, heard, now)

        now = 2_000L // the key shows up long after the announcement stopped being true
        assertTrue(store.addOrReplace(deskKey))

        assertEquals("past expires_at means refused, not delivered", 0, heard.delivered.size)
        assertEquals(0, engine.pendingAnnouncementCount(now))
        assertEquals(0, engine.seenSetSize(now))
        assertEquals(0, engine.reverifyPendingAnnouncements(now).delivered)
        assertEquals(0, heard.delivered.size)
    }

    @Test
    fun aPendingFrameOlderThanTheAgeBoundIsDroppedEvenIfItHasNotExpired() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        var now = 1_000L
        val engine = engine(store, { now }, heard)
        // Valid for 1800 s, so the frame itself is fine — the *wait* is what runs out.
        val raw = FrameCodec.encode(signedAlert(ttlSec = BleSpec.DEFAULT_BCAST_TTL_SEC, nowSec = 1_000L))
        assertParkedUnverified(engine.onReceiveRaw(raw, now), engine, heard, now)

        now = 1_000L + PendingAnnouncementWaitlist.DEFAULT_MAX_AGE_SEC + 1
        val drain = engine.reverifyPendingAnnouncements(now)

        assertEquals("the wait ran out before the key did", 1, drain.expired)
        assertEquals("a stale wait is refused, never verified", 0, drain.delivered)
        assertEquals(0, drain.stillPending)
        assertEquals("and it was never displayed", 0, heard.delivered.size)
        assertEquals(0, engine.pendingAnnouncementCount(now))
        // Nothing can resurrect it afterwards.
        assertEquals(0, engine.reverifyPendingAnnouncements(now).attempted)
        assertEquals(0, heard.delivered.size)
    }

    // --- 7. the key may arrive by a route that never notifies ------------------------------------------

    @Test
    fun aKeyInstalledByAnotherTableIsPickedUpEvenIfNobodyNotifies() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        var now = 1_000L
        // reverifyOnKeyArrival = false: nothing pushes the arrival into the engine, which is what a fetched-key
        // table that has not been taught about OrgKeyArrivalListener looks like from here.
        val engine = engine(store, { now }, heard, reverifyOnKeyArrival = false)
        val raw = FrameCodec.encode(signedAlert(text = "Fetched key announcement"))

        assertParkedUnverified(engine.onReceiveRaw(raw, now), engine, heard, now)
        assertTrue(store.addOrReplace(deskKey))
        assertEquals("no notification reached the engine", 0, heard.delivered.size)
        assertEquals(1, engine.pendingAnnouncementCount(now))

        // Nothing pulls it either... until the engine next looks. That look is safe and always available.
        val drain = engine.reverifyPendingAnnouncements(now)
        assertEquals(1, drain.delivered)
        assertEquals(0, drain.stillPending)
        assertEquals(1, heard.delivered.size)
        assertEquals("Fetched key announcement", heard.delivered.single().bcastBodyText)
    }

    @Test
    fun aResolvableKeyIsPickedUpByTheNextReceivedFrame() {
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard, reverifyOnKeyArrival = false)
        val raw = FrameCodec.encode(signedAlert(text = "Pulled at the next frame"))

        assertParkedUnverified(engine.onReceiveRaw(raw, 1_000L), engine, heard)
        assertTrue(store.addOrReplace(deskKey))
        assertEquals(0, heard.delivered.size)

        // Some unrelated frame arrives (a MSG from a friend): the held announcement is released first.
        val msg = LinkUpFrame(
            type = FrameType.MSG,
            flags = BleSpec.FLAG_NEEDS_RECEIPT,
            msgId = msgId(9),
            createdAt = 1_000L,
            ttlSec = BleSpec.DEFAULT_MSG_TTL_SEC,
            srcId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x42 }),
            dstId = own,
            payload = "hello".toByteArray(Charsets.UTF_8),
        )
        engine.onReceiveRaw(FrameCodec.encode(msg), 1_000L)

        assertEquals(1, heard.delivered.size)
        assertEquals("Pulled at the next frame", heard.delivered.single().bcastBodyText)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
    }

    // --- 8. what is NOT held ---------------------------------------------------------------------------

    @Test
    fun aBadSignatureOnArrivalIsStillAFinalDropAndIsNeverHeld() {
        val store = OrgKeyStore(initialKeys = listOf(deskKey))
        val heard = RecordingListener()
        val engine = engine(store, { 1_000L }, heard)
        val forged = signedAlert(seed = ByteArray(32) { 0x5A })
            .copy(srcId = Ed25519Crypto.orgSrcId(deskPub))
        val outcome = engine.onReceiveRaw(FrameCodec.encode(forged), 1_000L)

        assertTrue(outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.BAD_SIGNATURE, (outcome as ReceiveOutcome.Drop).reason)
        assertEquals("a verdict is not a wait", 0, engine.pendingAnnouncementCount(1_000L))
        assertEquals(0, heard.delivered.size)
    }

    @Test
    fun aKeyIdOutsideTheAnnouncementRangeIsNotHeld() {
        val store = OrgKeyStore()
        val engine = engine(store, { 1_000L })
        // key_id 0 is the self-signed report id (§7.1): an ALERT claiming it can never be verified by any key.
        val raw = FrameCodec.encode(signedAlert(keyId = 0))
        val outcome = engine.onReceiveRaw(raw, 1_000L)

        assertTrue(outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
    }

    @Test
    fun aHeatmapIsNeverHeldEvenWhenTheKeyIsMissing() {
        val store = OrgKeyStore()
        val engine = engine(store, { 1_000L })
        val payload = HeatGrid.encodeGridPayload(
            cells = listOf(HeatGrid.PayloadCell(239070057917L, 3, 2)),
            keyId = 1,
            snapshotAt = 1_000L,
        )
        val frame = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = msgId(4),
            createdAt = 1_000L,
            ttlSec = 300,
            srcId = Ed25519Crypto.orgSrcId(deskPub),
            dstId = broadcast,
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val outcome = engine.onReceiveRaw(FrameCodec.encode(frame), 1_000L)

        assertTrue("a 60 s snapshot is re-pulled, never queued", outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertEquals(0, engine.pendingAnnouncementCount(1_000L))
    }
}
