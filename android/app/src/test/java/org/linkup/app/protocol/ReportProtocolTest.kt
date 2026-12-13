package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * LOW-6c (b5f734cf) Android JUnit suite replaying EVERY vector in `core/reports/traces/report_vectors.json`
 * (including 41d63b1 symmetric rate limit + src_id_reserved) byte-for-byte, plus RelayEngine & MockReportSyncService.
 */
class ReportProtocolTest {

    /**
     * Reads the shared file itself, never a copy: a bundled duplicate of `report_vectors.json` used to
     * live in `app/src/test/resources/` and had already fallen 4 cases behind (the `bounds` group added
     * by REPORT-3VENUES), so every case core added after that point was silently skipped here.
     */
    private fun resolveRepoFile(relativePath: String): File {
        val candidates = listOf(
            File("../../$relativePath"), // cwd = android/app (Gradle :app:testDebugUnitTest)
            File("../$relativePath"),    // cwd = android
            File(relativePath),          // cwd = repo root
        )
        return candidates.firstOrNull { it.exists() }
            ?: error("Could not locate $relativePath in ${candidates.map { it.path }}")
    }

    private fun loadVectors(): JSONObject =
        JSONObject(resolveRepoFile("core/reports/traces/report_vectors.json").readText(Charsets.UTF_8))

    private fun orgKeysFrom(vectors: JSONObject): Map<Int, ByteArray> {
        val pkHex = vectors.getJSONObject("keys").getString("org_key_id_1_pk")
        return mapOf(1 to pkHex.hexToBytes())
    }

    @Test
    fun categoriesAndThresholdsMatchSpecVectorsExactly() {
        val vectors = loadVectors()
        val cats = vectors.getJSONArray("categories")
        assertEquals(cats.length(), ReportCategory.entries.size)
        for (i in 0 until cats.length()) {
            val c = cats.getJSONObject(i)
            val entry = ReportCategory.fromCode(c.getInt("code"))
            assertNotNull("Missing category ${c.getInt("code")}", entry)
            assertEquals(c.getString("id"), entry!!.id)
            assertEquals(c.getInt("threshold"), entry.threshold)
            assertEquals(c.getInt("ttlSec"), entry.ttlSec)
        }
        assertNull(ReportCategory.fromCode(10))
        assertNull(ReportCategory.fromCode(255))
    }

    @Test
    fun framesVectorsDecodeAndVerifyThroughBothReportProtocolAndFrameCodec() {
        val vectors = loadVectors()
        val orgKeys = orgKeysFrom(vectors)
        val orgStore = OrgKeyStore(listOf(OrganizerKey(1, orgKeys[1]!!, "Test Org")))
        val frames = vectors.getJSONArray("frames")
        assertTrue(frames.length() >= 6)

        for (i in 0 until frames.length()) {
            val v = frames.getJSONObject(i)
            val id = v.getString("id")
            val raw = v.getString("frame").hexToBytes()
            assertEquals(id, v.getInt("bytes"), raw.size)
            val expected = v.getJSONObject("expected")

            // 1. Direct ReportProtocol.decodeFrame check
            val decoded = ReportProtocol.decodeFrame(raw, orgKeys)
            assertTrue("Expected Ok for $id, got $decoded", decoded is ReportDecodeResult.Ok)
            val ev = (decoded as ReportDecodeResult.Ok).event
            assertEquals(id, expected.getString("kind"), ev.kindName)
            assertEquals(id, expected.getString("msgId"), ev.msgId)
            assertEquals(id, expected.getLong("createdAt"), ev.createdAt)
            assertEquals(id, expected.getInt("ttlSec"), ev.ttlSec)
            assertEquals(id, expected.getString("srcId"), ev.srcId)
            assertEquals(id, expected.getInt("hopCount"), ev.hopCount)
            when (ev) {
                is DecodedReportEvent.Report -> {
                    assertEquals(id, expected.getInt("category"), ev.category.code)
                    assertEquals(id, expected.getInt("latE6"), ev.latE6)
                    assertEquals(id, expected.getInt("lonE6"), ev.lonE6)
                }
                is DecodedReportEvent.Vote -> {
                    assertEquals(id, expected.getBoolean("yes"), ev.yes)
                    assertEquals(id, expected.getString("reportId"), ev.reportId)
                }
                is DecodedReportEvent.Resolve -> {
                    assertEquals(id, expected.getInt("keyId"), ev.keyId)
                    assertEquals(id, expected.getString("reportId"), ev.reportId)
                }
            }

            // 2. Full FrameCodec + OrgKeyStore verification parity
            val fc = FrameCodec.decode(raw)
            assertTrue("FrameCodec must accept $id, got $fc", fc is FrameDecodeResult.Ok)
            val frame = (fc as FrameDecodeResult.Ok).frame
            assertEquals(id, raw.toLowerHex(), FrameCodec.encode(frame).toLowerHex())
            val ver = orgStore.verifyBroadcast(frame)
            assertTrue("OrgKeyStore.verifyBroadcast must accept $id, got $ver", ver is BroadcastVerifyResult.Valid)
        }
    }

    @Test
    fun decodeErrorVectorsMatchExactReasons() {
        val vectors = loadVectors()
        val orgKeys = orgKeysFrom(vectors)
        val errors = vectors.getJSONArray("decode_errors")
        assertTrue(errors.length() >= 12)
        for (i in 0 until errors.length()) {
            val v = errors.getJSONObject(i)
            val id = v.getString("id")
            val raw = v.getString("frame").hexToBytes()
            val expectedReason = v.getJSONObject("expected").getString("reason")
            val res = ReportProtocol.decodeFrame(raw, orgKeys)
            assertTrue("Expected Error($expectedReason) for $id, got $res", res is ReportDecodeResult.Error)
            assertEquals(id, expectedReason, (res as ReportDecodeResult.Error).reason)
        }
    }

    @Test
    fun storeScenarioVectorsMatchEveryStepByteForByte() {
        val vectors = loadVectors()
        val orgKeys = orgKeysFrom(vectors)
        val scenarios = vectors.getJSONArray("scenarios")
        assertTrue(scenarios.length() >= 9)

        for (i in 0 until scenarios.length()) {
            val sc = scenarios.getJSONObject(i)
            val scId = sc.getString("id")
            val reportId = sc.getString("report_id")
            val steps = sc.getJSONArray("steps")
            val store = ReportStore()

            for (s in 0 until steps.length()) {
                val step = steps.getJSONObject(s)
                val raw = step.getString("frame").hexToBytes()
                val now = step.getLong("now")
                val expected = step.getJSONObject("expected")
                val decoded = ReportProtocol.decodeFrame(raw, orgKeys) as ReportDecodeResult.Ok
                val actualResult = store.apply(decoded.event)
                assertEquals("$scId step $s result", expected.getString("result"), actualResult)

                val actualState = store.state(reportId, now)
                if (expected.isNull("state")) {
                    assertNull("$scId step $s state", actualState)
                } else {
                    val expState = expected.getJSONObject("state")
                    assertNotNull("$scId step $s state", actualState)
                    assertEquals("$scId step $s yes", expState.getInt("yes"), actualState!!.yes)
                    assertEquals("$scId step $s no", expState.getInt("no"), actualState.no)
                    assertEquals("$scId step $s status", expState.getString("status"), actualState.status.wireName)
                }
            }
        }
    }

    @Test
    fun promptAndSenderRateLimitVectorsMatchExactly() {
        val vectors = loadVectors()
        val prompts = vectors.getJSONArray("prompt")
        for (i in 0 until prompts.length()) {
            val p = prompts.getJSONObject(i)
            val inp = p.getJSONObject("input")
            val status = ReportStatus.entries.first { it.wireName == inp.getString("status") }
            val actual = ReportProtocol.shouldPrompt(
                status = status,
                distanceM = inp.getDouble("distance"),
                isOwnReport = inp.getBoolean("isOwnReport"),
                alreadyVoted = inp.getBoolean("alreadyVoted"),
                alreadyPrompted = inp.getBoolean("alreadyPrompted"),
            )
            assertEquals(p.getString("id"), p.getBoolean("expected"), actual)
        }

        val rl = vectors.getJSONArray("rate_limit")
        for (i in 0 until rl.length()) {
            val item = rl.getJSONObject(i)
            val arr = item.getJSONArray("own_report_times")
            val times = List(arr.length()) { idx -> arr.getLong(idx) }
            val actual = ReportProtocol.canSendReport(times, item.getLong("now"))
            assertEquals(item.getString("id"), item.getBoolean("expected"), actual)
        }
    }

    @Test
    fun mockServerSyncMatchesServerContractVectors() {
        val vectors = loadVectors()
        val orgKeys = orgKeysFrom(vectors)
        val serverVec = vectors.getJSONObject("server")
        val getResp = serverVec.getJSONObject("get_active_response")
        val serverTime = getResp.getLong("server_time")

        val mock = MockReportSyncService(orgKeys = orgKeys, clockSec = { serverTime })
        val framesArr = getResp.getJSONArray("frames")
        for (i in 0 until framesArr.length()) {
            val postRes = mock.postFrame(framesArr.getString(i).hexToBytes())
            assertTrue("Expected server accept frame $i", postRes.accepted)
        }

        val active = mock.fetchActive(0L)
        val expRep = getResp.getJSONArray("reports").getJSONObject(0)
        assertEquals(1, active.reports.size)
        val got = active.reports[0]
        assertEquals(expRep.getString("report_id"), got.reportId)
        assertEquals(expRep.getInt("category"), got.category)
        assertEquals(expRep.getString("lat"), got.lat)
        assertEquals(expRep.getString("lon"), got.lon)
        assertEquals(expRep.getInt("yes"), got.yes)
        assertEquals(expRep.getInt("no"), got.no)
        assertEquals(expRep.getString("status"), got.status)
    }

    @Test
    fun relayEngineDeliversAndRelaysReportFramesWithoutPollutingAnnouncements() {
        val vectors = loadVectors()
        val orgKeys = orgKeysFrom(vectors)
        val orgStore = OrgKeyStore(listOf(OrganizerKey(1, orgKeys[1]!!, "Test Org")))
        val reportFrames = ArrayList<LinkUpFrame>()
        val announcements = ArrayList<LinkUpFrame>()

        val reportRaw = vectors.getJSONArray("frames").getJSONObject(0).getString("frame").hexToBytes()
        val decoded = ReportProtocol.decodeFrame(reportRaw, orgKeys) as ReportDecodeResult.Ok
        val now = decoded.event.createdAt + 10L

        val engine = RelayEngine(
            ownUserId = Bytes8.fromHex("d4d4d4d4d4d4d4d4"),
            orgKeyStore = orgStore,
            clockSec = { now },
            listener = object : RelayEventListener {
                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                    announcements.add(frame)
                }

                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    reportFrames.add(frame)
                }
            },
        )

        val outcome = engine.onReceiveRaw(reportRaw, now)
        assertTrue("Expected DeliverAndRelay, got $outcome", outcome is ReceiveOutcome.DeliverAndRelay)
        assertEquals(1, reportFrames.size)
        assertEquals(0, announcements.size)
        val relayed = (outcome as ReceiveOutcome.DeliverAndRelay).relayedFrame
        assertEquals(1, relayed.hopCount)
        assertTrue(ReportProtocol.decodeFrame(FrameCodec.encode(relayed), orgKeys) is ReportDecodeResult.Ok)
    }

    @Test
    fun releaseWordingForAllCategoriesExcludesEngineeringTerms() {
        val banned = listOf("HLL", "dBm", "Ed25519", "LOG-v1", "URI", "UTF-8", "BLE", "peer", "linkup://")
        for (cat in ReportCategory.entries) {
            for (term in banned) {
                assertFalse(
                    "Category label '${cat.label}' must not contain '$term'",
                    Regex("\\b${Regex.escape(term)}\\b", RegexOption.IGNORE_CASE).containsMatchIn(cat.label),
                )
            }
        }
    }
}
