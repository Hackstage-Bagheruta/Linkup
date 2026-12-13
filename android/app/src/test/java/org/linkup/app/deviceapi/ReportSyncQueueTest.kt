package org.linkup.app.deviceapi

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File
import java.nio.file.Files

/**
 * DEVICE-API: the offline-first queue. The promises under test are the non-negotiables of the change:
 * a captured frame is durable before it is sent, it is never lost to a failed upload, a terminal refusal
 * stops the retrying, and an unauthenticated install stops the pass instead of looping.
 */
class ReportSyncQueueTest {

    private val seed = "17e94fdb99ebc269e5c550ac04ac44403fc61ce7cd4fd7137a268171f9da9f84".hexToBytes()

    private fun tempDir(): File = Files.createTempDirectory("linkup-report-sync").toFile().also { it.deleteOnExit() }

    private fun queue(dir: File = tempDir(), max: Int = ReportSyncQueue.MAX_PENDING) =
        ReportSyncQueue(DirPendingFrameStore(dir), max)

    private fun client(vararg answers: DeviceApiHttpResult): DeviceApiClient {
        val transport = object : DeviceApiTransport {
            private val script = answers.toMutableList()
            val urls = ArrayList<String>()
            override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
                urls.add(url)
                return if (script.isEmpty()) DeviceApiHttpResult(0, "") else script.removeAt(0)
            }
        }
        return DeviceApiClient(
            baseUrl = "https://linkup.test",
            seedProvider = { seed },
            transport = transport,
            clockSec = { 1_797_100_000L },
        )
    }

    private fun frame(byte: Int, msgId: String): String = ("01" + "03" + byte.toString(16).padStart(2, '0')).repeat(6) + msgId

    private fun ok(msgId: String) = DeviceApiHttpResult(200, """{"accepted": true, "msg_id": "$msgId"}""")

    @Test
    fun aCapturedFrameIsOnDiskBeforeAnythingIsSentAndSurvivesAProcessKill() {
        val dir = tempDir()
        val first = queue(dir)
        assertTrue(first.enqueue("bf01a55f0f3e164a", frame(0x01, ""), nowSec = 100))
        assertEquals(1, first.size)

        // A new process: a fresh queue over the same directory still has the frame, byte for byte.
        val reopened = queue(dir)
        assertEquals(1, reopened.size)
        val restored = reopened.snapshot().single()
        assertEquals("bf01a55f0f3e164a", restored.msgIdHex)
        assertEquals(frame(0x01, ""), restored.frameHex)
        assertEquals(100L, restored.enqueuedAtSec)
        assertEquals(0, restored.attempts)
        assertTrue(reopened.hasDue(100))
    }

    @Test
    fun enqueueIsIdempotentByMessageIdAndRejectsJunk() {
        val q = queue()
        assertTrue(q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100))
        assertFalse("the same msg_id is not queued twice", q.enqueue("bf01a55f0f3e164a", frame(0x02, ""), 101))
        assertEquals(1, q.size)

        assertFalse("a short msg_id is not a LOW-6 id", q.enqueue("bf01", frame(0x03, ""), 102))
        assertFalse("odd-length hex is not a frame", q.enqueue("bf01a55f0f3e164b", "010", 103))
        assertFalse("non-hex is not a frame", q.enqueue("bf01a55f0f3e164c", "zzzz", 104))
        assertEquals(1, q.size)
    }

    @Test
    fun anAcceptedFrameLeavesTheQueueAndItsFileIsDeleted() {
        val dir = tempDir()
        val q = queue(dir)
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)
        assertEquals(1, dir.listFiles()!!.count { it.name.endsWith(DirPendingFrameStore.SUFFIX) })

        val result = q.drain(client(ok("bf01a55f0f3e164a")), nowSec = 100)
        assertEquals(1, result.attempted)
        assertEquals(1, result.accepted)
        assertEquals(0, q.size)
        assertEquals(0, dir.listFiles()!!.count { it.name.endsWith(DirPendingFrameStore.SUFFIX) })
    }

    @Test
    fun aFailedUploadKeepsTheFrameAndSchedulesADeterministicRetry() {
        val dir = tempDir()
        val q = queue(dir)
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)

        val offline = q.drain(client(DeviceApiHttpResult(0, "")), nowSec = 100)
        assertEquals(1, offline.retryScheduled)
        assertEquals("the frame stays queued", 1, q.size)
        val held = q.snapshot().single()
        assertEquals(1, held.attempts)
        assertEquals(100 + ReportSyncQueue.defaultBackoffSec(1), held.nextAttemptAtSec)
        assertFalse("it is not due before its retry time", q.hasDue(100))
        assertEquals(5L, q.nextDueInSec(100))

        // The retry bookkeeping is durable too: reopen and the schedule survives.
        assertEquals(held.nextAttemptAtSec, queue(dir).snapshot().single().nextAttemptAtSec)

        // Not due yet -> no socket work at all.
        assertEquals(0, q.drain(client(ok("bf01a55f0f3e164a")), nowSec = 104).attempted)
        assertEquals(1, q.size)

        // Due -> accepted and gone.
        val later = q.drain(client(ok("bf01a55f0f3e164a")), nowSec = held.nextAttemptAtSec)
        assertEquals(1, later.accepted)
        assertEquals(0, q.size)
    }

    @Test
    fun backoffGrowsAndIsCapped() {
        assertEquals(5L, ReportSyncQueue.defaultBackoffSec(1))
        assertEquals(15L, ReportSyncQueue.defaultBackoffSec(2))
        assertEquals(45L, ReportSyncQueue.defaultBackoffSec(3))
        assertEquals(120L, ReportSyncQueue.defaultBackoffSec(4))
        assertEquals(300L, ReportSyncQueue.defaultBackoffSec(5))
        assertEquals("capped, never unbounded", 300L, ReportSyncQueue.defaultBackoffSec(50))
        // The cap must stay well inside the shortest report TTL (20 min), or a retry would outlive its report.
        assertTrue(ReportSyncQueue.defaultBackoffSec(99) < 20 * 60)
    }

    @Test
    fun aTerminalRefusalDropsTheFrameInsteadOfRetryingForever() {
        val dir = tempDir()
        val q = queue(dir)
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)
        // The server decoded these exact bytes and said no (a tampered signature): retrying cannot help.
        val result = q.drain(client(DeviceApiHttpResult(400, """{"error": "signature"}""")), nowSec = 100)
        assertEquals(1, result.rejected)
        assertEquals(0, result.retryScheduled)
        assertEquals(0, q.size)
        assertEquals(0, dir.listFiles()!!.count { it.name.endsWith(DirPendingFrameStore.SUFFIX) })
    }

    @Test
    fun anUnauthenticatedInstallStopsThePassAndKeepsTheBacklog() {
        val q = queue()
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)
        q.enqueue("bf01a55f0f3e164b", frame(0x02, ""), 101)
        q.enqueue("bf01a55f0f3e164c", frame(0x03, ""), 102)

        // 401 + a failed enrollment: the whole install is unauthenticated, so one refused post is enough.
        val result = q.drain(
            client(DeviceApiHttpResult(401, """{"error": "unauthorized"}"""), DeviceApiHttpResult(400, """{"error": "bad_signature"}""")),
            nowSec = 100,
        )
        assertTrue(result.stoppedUnauthorized)
        assertEquals(1, result.attempted)
        assertEquals("nothing is dropped because of an auth failure", 3, q.size)
        assertEquals(1, result.retryScheduled)
    }

    @Test
    fun drainIsReentrantAndNeverDoublePosts() {
        val q = queue()
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)
        val c = client(ok("bf01a55f0f3e164a"))
        val first = q.drain(c, nowSec = 100)
        val second = q.drain(c, nowSec = 100)
        assertEquals(1, first.attempted)
        assertEquals("an empty queue has nothing to do", 0, second.attempted)
        assertEquals(0, q.size)
    }

    @Test
    fun theBacklogIsBoundedAndDropsTheOldestFirst() {
        val q = queue(max = 3)
        q.enqueue("0000000000000001", frame(0x01, ""), 1)
        q.enqueue("0000000000000002", frame(0x02, ""), 2)
        q.enqueue("0000000000000003", frame(0x03, ""), 3)
        q.enqueue("0000000000000004", frame(0x04, ""), 4)
        assertEquals(3, q.size)
        assertNull(q.snapshot().firstOrNull { it.msgIdHex == "0000000000000001" })
        assertEquals(1, q.droppedCount)
    }

    @Test
    fun aBuildWithoutAnHttpsOriginNeverDrains() {
        val q = queue()
        q.enqueue("bf01a55f0f3e164a", frame(0x01, ""), 100)
        val plaintext = DeviceApiClient(
            baseUrl = "http://linkup.test",
            seedProvider = { seed },
            transport = object : DeviceApiTransport {
                var calls = 0
                override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
                    calls++
                    return DeviceApiHttpResult(200, """{"accepted": true, "msg_id": "bf01a55f0f3e164a"}""")
                }
            },
        )
        assertEquals(DrainResult(), q.drain(plaintext, nowSec = 100))
        assertEquals("the frame waits for a usable build", 1, q.size)
    }

    @Test
    fun theCoordinatorFoldsTheServersExactCountsAndSignedFramesIntoTheStore() {
        val stream = javaClass.classLoader!!.getResourceAsStream("report_vectors.json")!!
        val vectors = org.json.JSONObject(stream.bufferedReader(Charsets.UTF_8).use { it.readText() })
        val server = vectors.getJSONObject("server")
        val expected = server.getJSONObject("get_active_response")
        val response = DeviceApiJson.readActiveReports(expected.toString())!!
        val orgKeys = mapOf(1 to vectors.getJSONObject("keys").getString("org_key_id_1_pk").hexToBytes())

        val q = queue()
        val coordinator = ReportSyncCoordinator(q, client(), now = { 1_797_100_120L })
        val store = org.linkup.app.protocol.ReportStore()

        // frames[] are applied exactly like radio copies: decoded, signature-checked, deduped by msg_id.
        val applied = coordinator.applyActive(response, store, orgKeys)
        assertEquals(expected.getJSONArray("frames").length(), applied)
        val snapshot = store.snapshot("bf01a55f0f3e164a", 1_797_100_120L)
        assertNotNull(snapshot)
        assertTrue("counts came from the server, so no \"~\"", snapshot!!.isServerExact)
        assertEquals(1, snapshot.yes)
        assertEquals(1, snapshot.no)
        assertEquals("1/3", snapshot.countLabel())

        // Re-applying the same feed must not double-count the frame (dedup by msg_id), and the exact
        // server tally stays exactly what the server said.
        coordinator.applyActive(response, store, orgKeys)
        assertEquals(1, store.snapshot("bf01a55f0f3e164a", 1_797_100_120L)!!.yes)
        assertEquals(1, store.snapshot("bf01a55f0f3e164a", 1_797_100_120L)!!.no)
    }

    @Test
    fun relayPostingFollowsTheServersOwnershipRule() {
        val stream = javaClass.classLoader!!.getResourceAsStream("report_vectors.json")!!
        val vectors = org.json.JSONObject(stream.bufferedReader(Charsets.UTF_8).use { it.readText() })
        val raw = vectors.getJSONArray("frames").getJSONObject(0).getString("frame").hexToBytes()
        val orgKeys = mapOf(1 to vectors.getJSONObject("keys").getString("org_key_id_1_pk").hexToBytes())

        // The same bytes both decoders accept: the LOW-6 one (semantics) and the frame codec (the header).
        assertTrue(org.linkup.app.protocol.ReportProtocol.decodeFrame(raw, orgKeys) is org.linkup.app.protocol.ReportDecodeResult.Ok)
        val frame = (org.linkup.app.protocol.FrameCodec.decode(raw) as org.linkup.app.protocol.FrameDecodeResult.Ok).frame

        val coordinator = ReportSyncCoordinator(queue(), client(), now = { 1_797_100_120L })

        // Own report -> postable.
        assertTrue(coordinator.shouldPostRelayedFrame(frame, frame.srcId.toHex()))
        // A stranger's frame with no trace of this install -> the server would answer 403 frame_not_owned.
        assertFalse(coordinator.shouldPostRelayedFrame(frame, "00000000000000ff"))
        // A frame this phone carried -> its own src_id is in the hop trace, so §5.1 allows the re-post.
        val relayed = frame.copy(
            hopCount = 1,
            hopTrace = listOf(org.linkup.app.protocol.Bytes8.fromHex("00000000000000ff")),
        )
        assertTrue(coordinator.shouldPostRelayedFrame(relayed, "00000000000000ff"))
    }
}
