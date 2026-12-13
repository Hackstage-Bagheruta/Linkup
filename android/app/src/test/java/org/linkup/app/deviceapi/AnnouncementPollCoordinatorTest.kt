package org.linkup.app.deviceapi

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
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
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex

class AnnouncementPollCoordinatorTest {

    private val baseUrl = "https://org.linkup.test"
    private val installSeed = ByteArray(32) { (it + 1).toByte() }
    private val orgSeed = ByteArray(32) { (0xA0 + it).toByte() }
    private val orgPubkey = Ed25519Crypto.publicKeyFromSeed(orgSeed)
    private val orgSrcId = Ed25519Crypto.orgSrcId(orgPubkey)
    private val ownUserId = Bytes8.fromHex("1122334455667788")
    private val trustedKeyId = 1
    private val trustedLabel = "Main Festival Desk"

    private data class RecordedRequest(
        val method: String,
        val url: String,
        val bearer: String?,
        val jsonBody: String?,
    )

    private class FakeTransport(
        private val handler: (RecordedRequest) -> DeviceApiHttpResult,
    ) : DeviceApiTransport {
        val requests = mutableListOf<RecordedRequest>()

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            val req = RecordedRequest(method, url, bearer, jsonBody)
            requests.add(req)
            return handler(req)
        }
    }

    private data class DeliveredBcast(
        val frame: LinkUpFrame,
        val key: OrganizerKey,
        val stageUpdate: StageUpdate?,
    )

    private fun newRelayEngine(
        nowProvider: () -> Long,
        delivered: MutableList<DeliveredBcast>,
        reportDelivered: MutableList<LinkUpFrame> = mutableListOf(),
        msgDelivered: MutableList<LinkUpFrame> = mutableListOf(),
    ): RelayEngine {
        val orgStore = OrgKeyStore(
            listOf(OrganizerKey(keyId = trustedKeyId, publicKey = orgPubkey, label = trustedLabel)),
        )
        return RelayEngine(
            ownUserId = ownUserId,
            orgKeyStore = orgStore,
            clockSec = nowProvider,
            listener = object : RelayEventListener {
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                    delivered.add(DeliveredBcast(frame, key, stageUpdate))
                }

                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    reportDelivered.add(frame)
                }

                override fun onMessageDelivered(frame: LinkUpFrame) {
                    msgDelivered.add(frame)
                }
            },
        )
    }

    private fun buildSignedBcastFrame(
        keyId: Int = trustedKeyId,
        seed: ByteArray = orgSeed,
        kind: BcastKind = BcastKind.ALERT,
        bodyUtf8: String = "Gates open at 18:00",
        createdAt: Long = 1_750_000_000L,
        ttlSec: Int = 1_800,
        msgIdHex: String = "aa00bb11cc22dd33",
        srcIdOverride: Bytes8? = null,
    ): LinkUpFrame {
        val bodyBytes = bodyUtf8.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + bodyBytes.size)
        payload[0] = keyId.toByte()
        payload[1] = kind.code
        System.arraycopy(bodyBytes, 0, payload, 2, bodyBytes.size)
        val pk = Ed25519Crypto.publicKeyFromSeed(seed)
        val srcId = srcIdOverride ?: Ed25519Crypto.orgSrcId(pk)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex(msgIdHex),
            createdAt = createdAt,
            ttlSec = ttlSec,
            srcId = srcId,
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val sig = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned))
        return unsigned.copy(signature = sig)
    }

    private fun enroll201Json(pubkeyHex: String): String = JSONObject()
        .put("enrolled", true)
        .put("install_pubkey", pubkeyHex)
        .put("device_token", pubkeyHex)
        .put("token_kind", "install_pubkey")
        .toString()

    private fun announcementJsonItem(
        id: String,
        kind: String,
        frameHex: String,
        keyId: Int = trustedKeyId,
        createdAt: Long = 1_750_000_000L,
        expiresTs: Long = 1_750_001_800L,
        untrustedTitle: String = "UNTRUSTED SERVER TITLE",
        untrustedBody: String = "UNTRUSTED SERVER BODY",
    ): JSONObject = JSONObject()
        .put("id", id)
        .put("msg_id", id)
        .put("kind", kind)
        .put("key_id", keyId)
        .put("created_at", createdAt)
        .put("expires_ts", expiresTs)
        .put("title", untrustedTitle)
        .put("body", untrustedBody)
        .put("frame_hex", frameHex)

    private fun feedJson(serverTime: Long, vararg items: JSONObject): String {
        val arr = JSONArray()
        for (item in items) arr.put(item)
        return JSONObject()
            .put("server_time", serverTime)
            .put("announcements", arr)
            .toString()
    }

    // 1. Valid signed ALERT + STAGE_UPDATE -> verified, delivered with exact signed body & label,
    //    cursor advances to server_time, second poll sends ?since=<server_time> and drops duplicate.
    @Test
    fun validSignedAnnouncementsDeliverAdvanceCursorAndDeduplicate() {
        var now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val alertFrame = buildSignedBcastFrame(
            kind = BcastKind.ALERT,
            bodyUtf8 = "Storm shelter at Hall B",
            createdAt = now - 20L,
            msgIdHex = "0102030405060708",
        )
        val stageBody = """{"stage":"Main","act":"Nova","next":"Pulse","queue_min":10,"crowd":2}"""
        val stageFrame = buildSignedBcastFrame(
            kind = BcastKind.STAGE_UPDATE,
            bodyUtf8 = stageBody,
            createdAt = now - 10L,
            msgIdHex = "1112131415161718",
        )
        val alertHex = FrameCodec.encode(alertFrame).toLowerHex()
        val stageHex = FrameCodec.encode(stageFrame).toLowerHex()
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()

        val transport = FakeTransport { req ->
            when {
                req.method == "POST" && req.url == "$baseUrl/device/v1/enroll" ->
                    DeviceApiHttpResult(201, enroll201Json(installPkHex))
                req.method == "GET" && req.url == "$baseUrl/device/v1/announcements?since=0" ->
                    DeviceApiHttpResult(
                        200,
                        feedJson(
                            1_750_000_120L,
                            announcementJsonItem("0102030405060708", "alert", alertHex),
                            announcementJsonItem("1112131415161718", "stage_update", stageHex),
                        ),
                    )
                req.method == "GET" && req.url == "$baseUrl/device/v1/announcements?since=1750000120" ->
                    DeviceApiHttpResult(
                        200,
                        feedJson(
                            1_750_000_200L,
                            announcementJsonItem("0102030405060708", "alert", alertHex),
                        ),
                    )
                else -> DeviceApiHttpResult(404, """{"error":"not_found"}""")
            }
        }
        val persistedCursors = mutableListOf<Long>()
        val client = DeviceApiClient(
            baseUrl = baseUrl,
            seedProvider = { installSeed },
            transport = transport,
            clockSec = { now },
        )
        val coordinator = AnnouncementPollCoordinator(
            client = client,
            relayEngine = relay,
            clockSec = { now },
            minPollIntervalSec = 60L,
            onCursorAdvanced = { persistedCursors.add(it) },
        )

        val first = coordinator.poll()
        assertTrue(first is AnnouncementPollCoordinator.PollOutcome.Completed)
        first as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(2, first.fetched)
        assertEquals(2, first.delivered)
        assertEquals(0, first.duplicate)
        assertEquals(0, first.rejected)
        assertEquals(1_750_000_120L, coordinator.sinceSec)
        assertEquals(listOf(1_750_000_120L), persistedCursors)

        // Verify exact signed body & organizer label (never the untrusted JSON title/body).
        assertEquals(2, delivered.size)
        assertEquals("Storm shelter at Hall B", delivered[0].frame.bcastBodyText)
        assertEquals(trustedLabel, delivered[0].key.label)
        assertEquals(stageBody, delivered[1].frame.bcastBodyText)
        assertNotNull(delivered[1].stageUpdate)
        assertEquals("Main", delivered[1].stageUpdate?.stage)
        assertEquals("Nova", delivered[1].stageUpdate?.act)

        // Both frames were queued at hop-0 for BLE mesh relay.
        val queued = relay.queuedFramesSnapshot()
        assertEquals(2, queued.size)
        assertTrue(queued.all { it.frame.hopCount == 0 && it.isOwn })

        // Advance clock past rate limit; second poll sends ?since=1750000120 and deduplicates cleanly.
        now += 65L
        val second = coordinator.poll()
        assertTrue(second is AnnouncementPollCoordinator.PollOutcome.Completed)
        second as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(1, second.fetched)
        assertEquals(0, second.delivered)
        assertEquals(1, second.duplicate)
        assertEquals(0, second.rejected)
        assertEquals(2, delivered.size)
        assertEquals(1_750_000_200L, coordinator.sinceSec)
        assertEquals(listOf(1_750_000_120L, 1_750_000_200L), persistedCursors)
    }

    // 2. Tampered signature / modified payload -> rejected, onBroadcastDelivered NOT called.
    @Test
    fun tamperedSignatureIsRejected() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val raw = FrameCodec.encode(buildSignedBcastFrame(createdAt = now - 10L))
        // Flip a byte in the trailing 64-byte signature.
        raw[raw.size - 1] = (raw[raw.size - 1].toInt() xor 0xFF).toByte()

        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(200, feedJson(now, announcementJsonItem("aa", "alert", raw.toLowerHex())))
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(0, outcome.delivered)
        assertEquals(1, outcome.rejected)
        assertTrue(delivered.isEmpty())
    }

    // 3. Unknown key_id (not in OrgKeyStore) -> rejected.
    @Test
    fun unknownKeyIdIsRejected() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val unknownSeed = ByteArray(32) { (0x55 + it).toByte() }
        val raw = FrameCodec.encode(
            buildSignedBcastFrame(keyId = 7, seed = unknownSeed, createdAt = now - 10L),
        )
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(200, feedJson(now, announcementJsonItem("bb", "alert", raw.toLowerHex(), keyId = 7)))
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(0, outcome.delivered)
        assertEquals(1, outcome.rejected)
        assertTrue(delivered.isEmpty())
    }

    // 4. src_id mismatch (valid key_id in store, wrong src_id in header) -> rejected.
    @Test
    fun srcIdMismatchIsRejected() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val wrongSrcId = Bytes8.fromHex("deadbeefcafebabe")
        assertFalse(wrongSrcId == orgSrcId)
        val raw = FrameCodec.encode(
            buildSignedBcastFrame(
                keyId = trustedKeyId,
                seed = orgSeed,
                createdAt = now - 10L,
                srcIdOverride = wrongSrcId,
            ),
        )
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(200, feedJson(now, announcementJsonItem("cc", "alert", raw.toLowerHex())))
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(0, outcome.delivered)
        assertEquals(1, outcome.rejected)
        assertTrue(delivered.isEmpty())
    }

    // 5. Expired frame -> rejected.
    @Test
    fun expiredFrameIsRejected() {
        val now = 1_750_005_000L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val raw = FrameCodec.encode(
            buildSignedBcastFrame(
                createdAt = now - 2_000L,
                ttlSec = 1_800,
            ),
        )
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(200, feedJson(now, announcementJsonItem("dd", "alert", raw.toLowerHex())))
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(0, outcome.delivered)
        assertEquals(1, outcome.rejected)
        assertTrue(delivered.isEmpty())
    }

    // 6. Malformed / empty frame_hex -> dropped by the DTO parser (nothing to verify) without crashing
    //    or blocking a valid sibling.
    @Test
    fun malformedAndEmptyFrameHexSkippedWithoutBlockingValidSibling() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val validRaw = FrameCodec.encode(
            buildSignedBcastFrame(bodyUtf8 = "Valid sibling alert", createdAt = now - 5L, msgIdHex = "2122232425262728"),
        )
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(
                200,
                feedJson(
                    now,
                    announcementJsonItem("bad-empty", "alert", ""),
                    announcementJsonItem("bad-odd", "alert", "abc"),
                    announcementJsonItem("bad-chars", "alert", "zzzz"),
                    announcementJsonItem("good", "alert", validRaw.toLowerHex()),
                ),
            )
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        // The three unusable frame_hex rows never reach the coordinator: DeviceApiJson.readAnnouncements
        // skips a row it cannot turn into bytes, so only the valid sibling is fetched.
        assertEquals(1, outcome.fetched)
        assertEquals(1, outcome.delivered)
        assertEquals(0, outcome.rejected)
        assertEquals(1, delivered.size)
        assertEquals("Valid sibling alert", delivered[0].frame.bcastBodyText)
    }

    // 7. Non-announcement frames (FrameType.MSG and BcastKind.REPORT) smuggled in announcements[] ->
    //    rejected by the announcement kind gate before reaching RelayEngine.
    @Test
    fun nonAnnouncementFramesSmuggledInFeedAreRejectedBeforeRelayEngine() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val reportDelivered = mutableListOf<LinkUpFrame>()
        val msgDelivered = mutableListOf<LinkUpFrame>()
        val relay = newRelayEngine({ now }, delivered, reportDelivered, msgDelivered)

        // Build a valid MSG frame addressed to ownUserId.
        val msgFrame = LinkUpFrame(
            type = FrameType.MSG,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex("3132333435363738"),
            createdAt = now - 5L,
            ttlSec = 3_600,
            srcId = Bytes8.fromHex("9988776655443322"),
            dstId = ownUserId,
            hopTrace = emptyList(),
            payload = "Smuggled DM".toByteArray(Charsets.UTF_8),
            signature = null,
        )
        val msgHex = FrameCodec.encode(msgFrame).toLowerHex()

        // Build a valid BCAST frame with BcastKind.REPORT.
        val reportPayload = ByteArray(ReportConstants.REPORT_PAYLOAD_LEN)
        reportPayload[0] = ReportConstants.SELF_SIGNED_KEY_ID.toByte()
        reportPayload[1] = BleSpec.BCAST_KIND_REPORT
        reportPayload[2] = ReportConstants.PAYLOAD_VERSION
        val installPk = Ed25519Crypto.publicKeyFromSeed(installSeed)
        System.arraycopy(installPk, 0, reportPayload, 12, 32)
        val reportUnsigned = LinkUpFrame(
            type = FrameType.BCAST,
            flags = 0x00,
            hopCount = 0,
            maxHops = BleSpec.DEFAULT_MAX_HOPS,
            reserved = 0x00,
            msgId = Bytes8.fromHex("4142434445464748"),
            createdAt = now - 5L,
            ttlSec = 1_800,
            srcId = Ed25519Crypto.orgSrcId(installPk),
            dstId = BleSpec.BROADCAST_ID,
            hopTrace = emptyList(),
            payload = reportPayload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        val reportFrame = reportUnsigned.copy(
            signature = Ed25519Crypto.sign(installSeed, FrameCodec.signedBytes(reportUnsigned)),
        )
        val reportHex = FrameCodec.encode(reportFrame).toLowerHex()

        val installPkHex = installPk.toLowerHex()
        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(
                200,
                feedJson(
                    now,
                    announcementJsonItem("msg", "alert", msgHex),
                    announcementJsonItem("rep", "alert", reportHex),
                ),
            )
        }
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
        )

        val outcome = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(2, outcome.fetched)
        assertEquals(0, outcome.delivered)
        assertEquals(2, outcome.rejected)
        assertTrue(delivered.isEmpty())
        assertTrue(reportDelivered.isEmpty())
        assertTrue(msgDelivered.isEmpty())
    }

    // 8. 401 on GET /device/v1/announcements -> triggers POST /device/v1/enroll once (verifying
    //    56-byte "linkup-org-enroll-v1" preimage + Authorization: Bearer <pubkey>) and retries GET once ->
    //    succeeds; second 401 returns Unauthorized without looping.
    @Test
    fun unauthorizedReEnrollsOnceVerifiesPreimageAndNeverLoops() {
        var now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val installPk = Ed25519Crypto.publicKeyFromSeed(installSeed)
        val installPkHex = installPk.toLowerHex()
        val alertRaw = FrameCodec.encode(buildSignedBcastFrame(createdAt = now - 5L))

        // Phase A: already enrolled, then GET returns 401 -> re-enrolls once -> retries GET -> 200.
        var getCalls = 0
        var enrollCalls = 0
        val transportA = FakeTransport { req ->
            when (req.method) {
                "POST" -> {
                    enrollCalls += 1
                    assertEquals("$baseUrl/device/v1/enroll", req.url)
                    assertEquals(null, req.bearer)
                    val body = JSONObject(req.jsonBody!!)
                    val pkHex = body.getString("install_pubkey")
                    val ts = body.getLong("ts")
                    val sigHex = body.getString("sig")
                    assertEquals(installPkHex, pkHex)
                    val preimage = DeviceEnrollment.timedSignedBytes(ts, pkHex.hexToBytes())
                    assertEquals(56, preimage.size)
                    assertEquals(
                        "linkup-org-enroll-v1",
                        String(preimage, 0, 20, Charsets.US_ASCII),
                    )
                    assertTrue(Ed25519Crypto.verify(installPk, preimage, sigHex.hexToBytes()))
                    DeviceApiHttpResult(201, enroll201Json(installPkHex))
                }
                "GET" -> {
                    getCalls += 1
                    assertEquals(installPkHex, req.bearer)
                    if (getCalls == 1) {
                        DeviceApiHttpResult(401, """{"error":"unauthorized"}""")
                    } else {
                        DeviceApiHttpResult(
                            200,
                            feedJson(now, announcementJsonItem("ok", "alert", alertRaw.toLowerHex())),
                        )
                    }
                }
                else -> error("unexpected method ${req.method}")
            }
        }
        val clientA = DeviceApiClient(baseUrl, { installSeed }, transportA, { now })
        // Pre-enroll so clientA.isEnrolled == true before the simulated server 401.
        assertNotNull(clientA.enroll())
        assertEquals(1, enrollCalls)

        val coordA = AnnouncementPollCoordinator(client = clientA, relayEngine = relay, clockSec = { now })
        val recovered = coordA.poll()
        assertTrue(recovered is AnnouncementPollCoordinator.PollOutcome.Completed)
        assertEquals(1, (recovered as AnnouncementPollCoordinator.PollOutcome.Completed).delivered)
        assertEquals(2, enrollCalls)
        assertEquals(2, getCalls)

        // Phase B: GET returns 401, re-enroll succeeds, retry GET ALSO returns 401 -> Unauthorized, no loop.
        var getCallsB = 0
        var enrollCallsB = 0
        val transportB = FakeTransport { req ->
            when (req.method) {
                "POST" -> {
                    enrollCallsB += 1
                    DeviceApiHttpResult(201, enroll201Json(installPkHex))
                }
                "GET" -> {
                    getCallsB += 1
                    DeviceApiHttpResult(401, """{"error":"unauthorized"}""")
                }
                else -> error("unexpected method ${req.method}")
            }
        }
        val clientB = DeviceApiClient(baseUrl, { installSeed }, transportB, { now })
        assertNotNull(clientB.enroll())
        assertEquals(1, enrollCallsB)

        val coordB = AnnouncementPollCoordinator(client = clientB, relayEngine = relay, clockSec = { now })
        val unauth = coordB.poll()
        assertEquals(AnnouncementPollCoordinator.PollOutcome.Unauthorized, unauth)
        assertEquals(2, enrollCallsB)
        assertEquals(2, getCallsB)
        assertFalse(clientB.isEnrolled)
    }

    // 9. Unconfigured / http:// base URL -> short-circuits with 0 transport calls.
    @Test
    fun unconfiguredAndPlaintextHttpShortCircuitWithZeroTransportCalls() {
        val now = 1_750_000_100L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)

        for (badUrl in listOf("", "http://org.linkup.test", "ftp://org.linkup.test")) {
            val transport = FakeTransport { error("transport must not be called for '$badUrl'") }
            val client = DeviceApiClient(baseUrl = badUrl, seedProvider = { installSeed }, transport = transport)
            assertFalse(client.configured)
            val direct = client.fetchAnnouncements(0L)
            assertTrue(direct is AnnouncementsFetchOutcome.Failed)
            assertEquals("not_configured", (direct as AnnouncementsFetchOutcome.Failed).error)

            val coordinator = AnnouncementPollCoordinator(client = client, relayEngine = relay, clockSec = { now })
            assertEquals(AnnouncementPollCoordinator.PollOutcome.Unconfigured, coordinator.poll())
            assertTrue(transport.requests.isEmpty())
        }
    }

    // 10. Symmetric rate limiting (minPollIntervalSec) and server-clock cursor never regresses.
    @Test
    fun symmetricRateLimitingAndNonRegressingServerCursor() {
        var now = 1_750_000_500L
        val delivered = mutableListOf<DeliveredBcast>()
        val relay = newRelayEngine({ now }, delivered)
        val installPkHex = Ed25519Crypto.publicKeyFromSeed(installSeed).toLowerHex()
        var serverTimeToReturn = 1_750_001_000L

        val transport = FakeTransport { req ->
            if (req.method == "POST") DeviceApiHttpResult(201, enroll201Json(installPkHex))
            else DeviceApiHttpResult(200, feedJson(serverTimeToReturn))
        }
        val cursorUpdates = mutableListOf<Long>()
        val coordinator = AnnouncementPollCoordinator(
            client = DeviceApiClient(baseUrl, { installSeed }, transport, { now }),
            relayEngine = relay,
            clockSec = { now },
            minPollIntervalSec = 60L,
            onCursorAdvanced = { cursorUpdates.add(it) },
        )

        val first = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(1_750_001_000L, first.serverTime)
        assertEquals(1_750_001_000L, coordinator.sinceSec)
        assertEquals(listOf(1_750_001_000L), cursorUpdates)

        // Forward inside 60 s window -> throttled.
        now += 30L
        assertEquals(AnnouncementPollCoordinator.PollOutcome.Throttled, coordinator.poll())

        // Backward clock jump inside 60 s window -> also throttled (symmetric rate limit).
        now = 1_750_000_470L
        assertEquals(AnnouncementPollCoordinator.PollOutcome.Throttled, coordinator.poll())

        // Advance >= 60 s past last attempt; server returns an OLDER server_time -> cursor must NOT regress.
        now = 1_750_000_560L
        serverTimeToReturn = 1_750_000_900L
        val second = coordinator.poll() as AnnouncementPollCoordinator.PollOutcome.Completed
        assertEquals(1_750_000_900L, second.serverTime)
        assertEquals(1_750_001_000L, coordinator.sinceSec)
        assertEquals(listOf(1_750_001_000L), cursorUpdates)
    }
}
