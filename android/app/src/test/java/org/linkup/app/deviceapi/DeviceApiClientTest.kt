package org.linkup.app.deviceapi

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex

/**
 * DEVICE-API: the client's contract against `server/org/server.mjs`, driven through a fake transport so
 * every branch (enroll, 401 recovery, terminal refusal, retryable failure, dead network) is asserted
 * without a socket.
 */
class DeviceApiClientTest {

    /** Records every request and replays a scripted answer per call, in order. */
    private class FakeTransport(private val answers: MutableList<DeviceApiHttpResult>) : DeviceApiTransport {
        val requests = ArrayList<Triple<String, String, String?>>()

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            requests.add(Triple(method, url, jsonBody))
            return if (answers.isEmpty()) DeviceApiHttpResult(0, "") else answers.removeAt(0)
        }

        fun bodiesOf(pathSuffix: String): List<String> =
            requests.filter { it.second.endsWith(pathSuffix) }.mapNotNull { it.third }

        fun countOf(pathSuffix: String): Int = requests.count { it.second.endsWith(pathSuffix) }
    }

    private val seed = "17e94fdb99ebc269e5c550ac04ac44403fc61ce7cd4fd7137a268171f9da9f84".hexToBytes()
    private val pubkeyHex = Ed25519Crypto.publicKeyFromSeed(seed).toLowerHex()

    private fun client(
        transport: DeviceApiTransport,
        clock: () -> Long = { 1_797_100_000L },
        minEnrollIntervalSec: Long = 30,
    ) = DeviceApiClient(
        baseUrl = "https://linkup.test",
        seedProvider = { seed },
        transport = transport,
        clockSec = clock,
        minEnrollIntervalSec = minEnrollIntervalSec,
    )

    private fun enrollOk() = DeviceApiHttpResult(
        201,
        """{"enrolled": true, "install_pubkey": "$pubkeyHex", "device_token": "$pubkeyHex", "token_kind": "install_pubkey"}""",
    )

    private val frameHex = "0103000002" + "00".repeat(30)

    @Test
    fun enrollSignsTheRuledPreimageWithTheInstallKeyAndSendsAPubkeyBearer() {
        val transport = FakeTransport(mutableListOf(enrollOk()))
        val c = client(transport)
        val response = c.enroll()
        assertNotNull(response)
        assertTrue(response!!.bearerIsInstallPubkey)
        assertTrue(c.isEnrolled)

        assertEquals(1, transport.countOf(DeviceApiPaths.ENROLL))
        val body = JSONObject(transport.bodiesOf(DeviceApiPaths.ENROLL).single())
        assertEquals(pubkeyHex, body.getString("install_pubkey"))
        val ts = body.getLong("ts")
        val sig = body.getString("sig").hexToBytes()

        // The signature must verify over exactly the 56 bytes the server recomputes.
        val preimage = DeviceEnrollment.timedSignedBytes(ts, pubkeyHex.hexToBytes())
        assertEquals(56, preimage.size)
        assertTrue(
            "Ed25519 over linkup-org-enroll-v1 || ts || pubkey",
            Ed25519Crypto.verify(pubkeyHex.hexToBytes(), preimage, sig),
        )
        // …and not over the 55-byte v1.2 bridge (this client sends the RULED form, with `ts`).
        val bridge = (DeviceEnrollment.TIMED_DOMAIN.substringBefore("-org") + "-device-enroll-v1")
        assertFalse(Ed25519Crypto.verify(pubkeyHex.hexToBytes(), bridge.toByteArray(Charsets.US_ASCII) + pubkeyHex.hexToBytes(), sig))

        // The bearer on every authenticated route IS the install pubkey.
        c.postFrameHex(frameHex)
        assertEquals(pubkeyHex, c.bearer())
    }

    @Test
    fun unauthorizedReEnrollsOnceAndRetriesTheSameFrameOnce() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
                enrollOk(),
                DeviceApiHttpResult(200, """{"accepted": true, "msg_id": "bf01a55f0f3e164a"}"""),
            )
        )
        val c = client(transport)
        val outcome = c.postFrameHex(frameHex)
        assertTrue("the retry after a successful enrollment is accepted", outcome is FramePostOutcome.Accepted)
        assertEquals("bf01a55f0f3e164a", (outcome as FramePostOutcome.Accepted).response.msgId)

        // Exactly: one refused post, one enrollment, one retry.
        assertEquals(2, transport.countOf(DeviceApiPaths.FRAMES))
        assertEquals(1, transport.countOf(DeviceApiPaths.ENROLL))
        // Both posts carried the SAME signed bytes; nothing was re-signed.
        val posts = transport.bodiesOf(DeviceApiPaths.FRAMES)
        assertEquals(posts[0], posts[1])
        assertEquals(frameHex, JSONObject(posts[0]).getString("frame"))
        assertTrue(c.isEnrolled)
    }

    @Test
    fun aSecondUnauthorizedGivesUpInsteadOfLooping() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
                enrollOk(),
                DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
            )
        )
        val c = client(transport)
        assertEquals(FramePostOutcome.Unauthorized, c.postFrameHex(frameHex))
        assertFalse(c.isEnrolled)
        assertEquals("exactly one re-enrollment", 1, transport.countOf(DeviceApiPaths.ENROLL))
        assertEquals("and exactly one retry", 2, transport.countOf(DeviceApiPaths.FRAMES))
    }

    @Test
    fun aFailingEnrollmentStopsAtUnauthorizedWithoutARetryLoop() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
                DeviceApiHttpResult(400, """{"error": "bad_signature"}"""),
            )
        )
        val c = client(transport)
        assertEquals(FramePostOutcome.Unauthorized, c.postFrameHex(frameHex))
        assertEquals("no second frame post", 1, transport.countOf(DeviceApiPaths.FRAMES))
        assertEquals(1, transport.countOf(DeviceApiPaths.ENROLL))
    }

    @Test
    fun repeatedUnauthorizedAnswersCannotStormTheEnrollmentRoute() {
        // Every post 401s and every enrollment 429s: the interval guard bounds enrollment attempts even
        // if the caller keeps trying within the same second.
        var now = 1_797_100_000L
        val transport = object : DeviceApiTransport {
            var enrolls = 0
            var frames = 0
            override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
                if (url.endsWith(DeviceApiPaths.ENROLL)) {
                    enrolls++
                    return DeviceApiHttpResult(429, """{"error": "rate_limited"}""")
                }
                frames++
                return DeviceApiHttpResult(401, """{"error": "unauthorized"}""")
            }
        }
        val c = client(transport, clock = { now })
        repeat(5) { assertEquals(FramePostOutcome.Unauthorized, c.postFrameHex(frameHex)) }
        assertEquals("at most one forced enrollment inside the window", 1, transport.enrolls)
        assertEquals(5, transport.frames)

        now += 31
        c.postFrameHex(frameHex)
        assertEquals("the next window may try once more", 2, transport.enrolls)
    }

    @Test
    fun decoderVerdictsAndLifecycleRefusalsAreTerminal() {
        // 400 carries the LOW-6 decoder's own word, verbatim (§4 ruling D3): these exact bytes can never
        // be accepted, so the queue must not retry them.
        for (word in listOf("signature", "category", "out_of_bounds", "ttl", "payload_len", "src_id", "unknown_kind")) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(400, """{"error": "$word"}""")))
            val outcome = client(transport).postFrameHex(frameHex)
            assertTrue("$word is terminal", outcome is FramePostOutcome.Rejected)
            assertEquals(word, (outcome as FramePostOutcome.Rejected).error)
            assertEquals(400, outcome.httpStatus)
        }
        // hex/length refusals carry the decoder's word as `reason`.
        val bad = client(FakeTransport(mutableListOf(DeviceApiHttpResult(400, """{"error": "frame_hex_invalid", "reason": "length"}"""))))
            .postFrameHex(frameHex) as FramePostOutcome.Rejected
        assertEquals("frame_hex_invalid", bad.error)
        assertEquals("length", bad.reason)

        // 403: a phone can never resolve, and a frame it cannot prove carriage for is refused for good.
        val resolve = client(FakeTransport(mutableListOf(DeviceApiHttpResult(403, """{"error": "resolve_not_allowed"}"""))))
            .postFrameHex(frameHex) as FramePostOutcome.Rejected
        assertEquals("resolve_not_allowed", resolve.error)
        val notMine = client(
            FakeTransport(mutableListOf(DeviceApiHttpResult(403, """{"error": "frame_not_owned", "reason": "src_id_mismatch", "msg_id": "bf01a55f0f3e164a"}""")))
        ).postFrameHex(frameHex) as FramePostOutcome.Rejected
        assertEquals("frame_not_owned", notMine.error)
        assertEquals("bf01a55f0f3e164a", notMine.msgId)

        // 409: the report's lifecycle already decided — also terminal.
        for (word in listOf("own_report", "already_resolved", "expired")) {
            val outcome = client(FakeTransport(mutableListOf(DeviceApiHttpResult(409, """{"error": "$word", "msg_id": "bf01a55f0f3e164a"}"""))))
                .postFrameHex(frameHex)
            assertEquals(word, (outcome as FramePostOutcome.Rejected).error)
        }
    }

    @Test
    fun rateLimitsAndServerFaultsStayRetryable() {
        for (status in listOf(429, 500, 503, 504, 0)) {
            val body = if (status == 429) """{"error": "rate_limited"}""" else ""
            val outcome = client(FakeTransport(mutableListOf(DeviceApiHttpResult(status, body)))).postFrameHex(frameHex)
            assertTrue("$status must stay queued", outcome is FramePostOutcome.Retryable)
            assertEquals(status, (outcome as FramePostOutcome.Retryable).httpStatus)
        }
        // `pending_limit` is the server's pending-vote ceiling: temporary by construction.
        val pendingLimit = client(FakeTransport(mutableListOf(DeviceApiHttpResult(429, """{"error": "pending_limit"}"""))))
            .postFrameHex(frameHex)
        assertTrue(pendingLimit is FramePostOutcome.Retryable)
        assertEquals("pending_limit", (pendingLimit as FramePostOutcome.Retryable).error)
    }

    @Test
    fun fetchActiveParsesTheVectorsBodyAndSurvivesJunk() {
        val stream = javaClass.classLoader!!.getResourceAsStream("report_vectors.json")!!
        val vectors = JSONObject(stream.bufferedReader(Charsets.UTF_8).use { it.readText() })
        val expected = vectors.getJSONObject("server").getJSONObject("get_active_response")
        val body = expected.toString()
        val outcome = client(FakeTransport(mutableListOf(DeviceApiHttpResult(200, body)))).fetchActiveDetailed(0)
        assertTrue(outcome is ActiveFetchOutcome.Ok)
        val response = (outcome as ActiveFetchOutcome.Ok).response
        assertEquals(expected.getJSONArray("reports").length(), response.reports.size)
        assertEquals("43.965850", response.reports[0].lat)
        // frames[] is the convergence feed: every REPORT the server holds plus the RESOLVE frames.
        assertEquals(expected.getJSONArray("frames").length(), response.frames.size)

        // A malformed body is a failure, never an exception and never an empty "success".
        val junk = client(FakeTransport(mutableListOf(DeviceApiHttpResult(200, "{oops")))).fetchActiveDetailed(0)
        assertTrue(junk is ActiveFetchOutcome.Failed)
        // And a 401 on the feed takes the same single-recovery path.
        val unauthorized = client(
            FakeTransport(
                mutableListOf(
                    DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
                    enrollOk(),
                    DeviceApiHttpResult(401, """{"error": "unauthorized"}"""),
                )
            )
        ).fetchActiveDetailed(0)
        assertEquals(ActiveFetchOutcome.Unauthorized, unauthorized)
    }

    @Test
    fun aBuildWithNoHttpsOriginNeverOpensASocket() {
        val transport = FakeTransport(mutableListOf())
        val plaintext = DeviceApiClient(
            baseUrl = "http://linkup.test",
            seedProvider = { seed },
            transport = transport,
        )
        assertFalse(plaintext.configured)
        assertEquals(null, plaintext.enroll())
        assertTrue(plaintext.postFrameHex(frameHex) is FramePostOutcome.Retryable)
        assertNull(plaintext.fetchActiveDetailed(0).let { if (it is ActiveFetchOutcome.Ok) it else null })
        assertTrue("no request may leave a build without an HTTPS origin", transport.requests.isEmpty())

        // Same for a garbage override: refused, not "fixed up".
        assertFalse(DeviceApiClient("linkup.test", { seed }, transport).configured)
        assertTrue(transport.requests.isEmpty())
    }

    @Test
    fun theReportSyncInterfaceKeepsTheLow6ContractHonest() {
        // §6 `postFrame` -> accepted with the server's msg_id; a refusal carries the server's own word.
        val ok = client(FakeTransport(mutableListOf(DeviceApiHttpResult(200, """{"accepted": true, "msg_id": "bf01a55f0f3e164a"}"""))))
            .postFrame(frameHex.hexToBytes())
        assertTrue(ok.accepted)
        assertEquals("bf01a55f0f3e164a", ok.msgId)

        val refused = client(FakeTransport(mutableListOf(DeviceApiHttpResult(400, """{"error": "signature"}"""))))
            .postFrame(frameHex.hexToBytes())
        assertFalse(refused.accepted)
        assertEquals("signature", refused.reason)

        // §6 `fetchActive` -> empty response on failure instead of a throw (it is called from a drain).
        val empty = client(FakeTransport(mutableListOf(DeviceApiHttpResult(0, "")))).fetchActive(0)
        assertEquals(0L, empty.serverTime)
        assertTrue(empty.reports.isEmpty())
    }

    @Test
    fun installIdentityIsTheAnonymousReportKey() {
        val c = client(FakeTransport(mutableListOf()))
        assertEquals(pubkeyHex, c.installPubkeyHex())
        // The server binds a frame to the install: src_id == SHA-256(install_pubkey)[0..8].
        assertEquals("976b1f341cbdd4ff", c.installSrcIdHex())
    }
}
