package org.linkup.app.deviceapi

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.toLowerHex

/**
 * ANNOUNCE-SYNC-ANDROID, proven end to end rather than assumed: a real desk-shaped
 * `GET /device/v1/announcements` answer, through the real [DeviceApiClient] → [ReportSyncCoordinator] →
 * `RelayEngine.onReceiveRaw` chain, with the organizer key arriving over `GET /org/v1/keys` (the fetched
 * table) instead of a bundled file.
 *
 * Nothing here stubs the verifier: the frame is genuinely Ed25519-signed by the desk seed, and the only
 * synthetic parts are the socket ([DeviceApiTransport]) and the clock. That is what makes the three claims
 * below checkable:
 *
 *  1. a fetched announcement is reported as a signed frame and **verified with the fetched org key**;
 *  2. the desk's unsigned `title`/`body` are never what reaches the screen (the frame is);
 *  3. a row whose `key_id` this phone cannot resolve is **held**, not dropped, and shows up only once the
 *     key arrives — the ANNOUNCE-PENDING-KEYS rule, exercised through the HTTP path.
 *
 * The `?since=` + no-token shape of the live route is the reason this is a JVM test: `/device/v1/announcements`
 * answers 401 without a device token, so a live announcement needs an enrolled install or the local server.
 */
class AnnouncementsHttpReceiveTest {

    private val own = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x11 })
    private val broadcast = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0xFF.toByte() })
    private val installSeed = ByteArray(32) { (it + 3).toByte() }

    /** The desk's signing key (a test seed, never the deployed one). */
    private val deskSeed = ByteArray(32) { (it + 7).toByte() }
    private val deskPub = Ed25519Crypto.publicKeyFromSeed(deskSeed)
    private val deskKey = OrganizerKey(1, deskPub, "Desk")

    private class FakeTransport(private val routes: (String) -> DeviceApiHttpResult) : DeviceApiTransport {
        val urls = ArrayList<String>()
        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            urls.add(url)
            return routes(url)
        }
    }

    private fun msgId(seed: Int) = Bytes8(ByteArray(BleSpec.ID_SIZE) { (seed + 0x50).toByte() })

    /** A correctly signed ALERT, byte-for-byte what the desk's `signBcast` produces for an announcement. */
    private fun signedAlert(
        text: String = "Gate B is closed, use gate C",
        keyId: Int = 1,
        createdAt: Long = NOW,
        ttlSec: Int = BleSpec.DEFAULT_BCAST_TTL_SEC,
        id: Bytes8 = msgId(1),
        seed: ByteArray = deskSeed,
    ): LinkUpFrame {
        val body = text.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + body.size)
        payload[0] = keyId.toByte()
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(body, 0, payload, 2, body.size)
        val unsigned = LinkUpFrame(
            type = org.linkup.app.protocol.FrameType.BCAST,
            msgId = id,
            createdAt = createdAt,
            ttlSec = ttlSec,
            srcId = Ed25519Crypto.orgSrcId(Ed25519Crypto.publicKeyFromSeed(seed)),
            dstId = broadcast,
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        return unsigned.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned)))
    }

    /** The `200` body of `GET /device/v1/announcements` for these frames (§5.3). */
    private fun announcementsBody(frames: List<LinkUpFrame>): String {
        val rows = frames.mapIndexed { i, f ->
            // The desk's row text is deliberately WRONG: §5.3 says the authoritative value is inside the
            // frame, so a phone that rendered `title`/`body` would show this string instead.
            JSONObject()
                .put("msg_id", f.msgId.toHex())
                .put("kind", "alert")
                .put("key_id", f.bcastKeyId ?: 0)
                .put("created_at", f.createdAt)
                .put("expires_at", f.expiresAt)
                .put("title", "WRONG ROW TITLE")
                .put("body", "WRONG ROW BODY $i")
                .put("frame_hex", FrameCodec.encode(f).toLowerHex())
        }
        return JSONObject()
            .put("server_time", NOW)
            .put("announcements", org.json.JSONArray(rows))
            .toString()
    }

    /** `200` body of `GET /org/v1/keys` for the desk key. */
    private fun orgKeysBody(key: OrganizerKey): String = JSONObject()
        .put("keys", org.json.JSONArray(listOf(
            JSONObject()
                .put("key_id", key.keyId)
                .put("pk", key.publicKey.toLowerHex())
                .put("label", key.label),
        )))
        .put("authoritative_key_ids", org.json.JSONArray(listOf(key.keyId)))
        .put("precedence", "server_wins")
        .toString()

    private class RecordingListener : RelayEventListener {
        val delivered = ArrayList<LinkUpFrame>()
        override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
            delivered.add(frame)
        }
    }

    @Test
    fun aFetchedAnnouncementIsVerifiedWithTheFetchedKeyAndReachesTheAnnouncementsList() {
        val frame = signedAlert(text = "Main stage delayed 15 min")
        val store = OrgKeyStore() // ships empty in a release build: no bundled key at all
        val heard = RecordingListener()
        val engine = RelayEngine(ownUserId = own, orgKeyStore = store, clockSec = { NOW }, listener = heard)

        var announcementsBodyServed: String? = null
        val transport = FakeTransport { url ->
            when {
                url.contains("/org/v1/keys") -> DeviceApiHttpResult(200, orgKeysBody(deskKey))
                url.contains("/device/v1/announcements") ->
                    DeviceApiHttpResult(200, announcementsBodyServed.orEmpty())
                url.contains("/device/v1/enroll") -> DeviceApiHttpResult(201, ENROLL_BODY)
                else -> DeviceApiHttpResult(404, """{"error":"not_found"}""")
            }
        }
        val client = DeviceApiClient(
            baseUrl = "https://desk.test",
            seedProvider = { installSeed },
            transport = transport,
            clockSec = { NOW },
        )
        val sync = ReportSyncCoordinator(
            queue = ReportSyncQueue(EmptyStore()),
            client = client,
            now = { NOW },
        )

        // 1. The key round, exactly as the service does it before the feed: the desk's public key lands in
        //    the store's FETCHED table.
        val fetcher = OrgKeysFetcher(baseUrl = "https://desk.test", transport = transport, clockSec = { NOW })
        val fetched = fetcher.refresh()
        assertTrue("key fetch must succeed, got $fetched", fetched is OrgKeyFetchOutcome.Fetched)
        store.trustFetched((fetched as OrgKeyFetchOutcome.Fetched).keys)
        assertTrue("the fetched table owns key_id 1", store.fetched().any { it.keyId == 1 })

        // 2. The feed: the client reports the row as hex, the coordinator hands it back untouched.
        announcementsBodyServed = announcementsBody(listOf(frame))
        val raw = sync.pullAnnouncementFrames(0L)
        assertNotNull("the announcement feed must answer, transport saw ${transport.urls}", raw)
        assertEquals(1, raw!!.size)

        // 3. The one receive path the service uses (`handleIncomingFrame` → this call).
        val outcome = engine.onReceiveRaw(raw.single(), NOW, locallyFetched = true)
        assertFalse("a correctly signed fetched announcement must verify, got $outcome", outcome is ReceiveOutcome.Drop)
        assertTrue(
            "it is delivered (Deliver, or Deliver+Relay when this phone still has hops to spend): $outcome",
            outcome is ReceiveOutcome.Deliver || outcome is ReceiveOutcome.DeliverAndRelay,
        )
        assertEquals("and it is on the announcements list exactly once", 1, heard.delivered.size)
        assertEquals(
            "the text on screen comes from the signed frame, never the desk's row",
            "Main stage delayed 15 min",
            heard.delivered.single().bcastBodyText,
        )
        assertEquals(0, engine.pendingAnnouncementCount(NOW))
        assertEquals("and the msg_id is now in the shared dedup set", 1, engine.seenSetSize(NOW))
    }

    @Test
    fun anAnnouncementForAKeyThisPhoneLacksIsHeldByTheHttpPathNotDropped() {
        // The desk signs with key_id 2 and this phone only ever fetched key 1.
        val otherSeed = ByteArray(32) { (it + 61).toByte() }
        val frame = signedAlert(text = "Security: east gate evacuation", keyId = 2, seed = otherSeed)
        val store = OrgKeyStore()
        val heard = RecordingListener()
        val engine = RelayEngine(ownUserId = own, orgKeyStore = store, clockSec = { NOW }, listener = heard)

        val transport = FakeTransport { url ->
            when {
                url.contains("/device/v1/announcements") -> DeviceApiHttpResult(200, announcementsBody(listOf(frame)))
                else -> DeviceApiHttpResult(404, """{"error":"not_found"}""")
            }
        }
        val client = DeviceApiClient("https://desk.test", { installSeed }, transport, clockSec = { NOW })
        val sync = ReportSyncCoordinator(ReportSyncQueue(EmptyStore()), client) { NOW }
        val raw = sync.pullAnnouncementFrames(0L)!!.single()

        val outcome = engine.onReceiveRaw(raw, NOW, locallyFetched = true)
        assertTrue("the engine verdict is the canonical unknown_key drop", outcome is ReceiveOutcome.Drop)
        assertEquals(DropReason.UNKNOWN_KEY, (outcome as ReceiveOutcome.Drop).reason)
        assertEquals("but the announcement is HELD, not lost", 1, engine.pendingAnnouncementCount(NOW))
        assertEquals("and nothing was displayed", 0, heard.delivered.size)
        assertEquals("nor remembered as seen", 0, engine.seenSetSize(NOW))

        // The key for id 2 arrives; the held HTTP row is re-verified and finally shown, once.
        val otherKey = OrganizerKey(2, Ed25519Crypto.publicKeyFromSeed(otherSeed), "Desk 2")
        store.trustFetched(listOf(otherKey))
        store.notifyKeyArrived(2)
        assertEquals(1, heard.delivered.size)
        assertEquals("Security: east gate evacuation", heard.delivered.single().bcastBodyText)
        assertEquals(0, engine.pendingAnnouncementCount(NOW))
    }

    @Test
    fun aFeedRowWithAnUnusableFrameIsSkippedNotFatal() {
        val good = signedAlert(text = "ok")
        val body = JSONObject()
            .put("server_time", NOW)
            .put("announcements", org.json.JSONArray(listOf(
                JSONObject().put("msg_id", "0011223344556677").put("frame_hex", "zzz"),
                JSONObject().put("msg_id", "0011223344556688"),
                JSONObject().put("msg_id", good.msgId.toHex()).put("frame_hex", FrameCodec.encode(good).toLowerHex()),
            )))
            .toString()
        val transport = FakeTransport { DeviceApiHttpResult(200, body) }
        val client = DeviceApiClient("https://desk.test", { installSeed }, transport, clockSec = { NOW })
        val sync = ReportSyncCoordinator(ReportSyncQueue(EmptyStore()), client) { NOW }

        val raw = sync.pullAnnouncementFrames(0L)
        assertNotNull(raw)
        assertEquals("only the usable frame survives", 1, raw!!.size)
        assertFalse("a garbage row must not become a zero-length frame", raw.single().isEmpty())
    }

    /** No report is enqueued in these tests, so the durable queue is simply empty. */
    private class EmptyStore : PendingFrameStore {
        override fun load(): List<PendingReportFrame> = emptyList()
        override fun upsert(entry: PendingReportFrame) = Unit
        override fun remove(msgIdHex: String) = Unit
        override fun clear() = Unit
    }

    private companion object {
        const val NOW = 1_797_126_000L
        const val ENROLL_BODY =
            """{"enrolled":true,"bearer_is_install_pubkey":true,"install_src_id":"0000000000000000"}"""
    }
}
