package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.uplink.OrgDeviceSync

/**
 * ORG-ANDROID (task `4971d189`) item 3: the LOW-6 §6 transport mapping, both directions, plus the
 * idempotency key the server dedups on. No sockets: the pure map/parse helpers are exercised, the
 * HTTP layer above them is a thin `HttpURLConnection` wrapper.
 */
class ReportSyncTransportTest {

    private val reportSeed = ByteArray(32) { 11 }
    private val voterSeed = ByteArray(32) { 22 }
    private val reportId = Bytes8.fromHex("0102030405060708")

    private fun reportFrame(msgIdHex: String = "a1b2c3d4e5f60718"): ByteArray =
        FrameCodec.encode(
            ReportProtocol.buildReportFrame(
                seed32 = reportSeed,
                msgId = Bytes8.fromHex(msgIdHex),
                createdAt = 1_797_100_000L,
                category = ReportCategory.MEDICAL,
                lat = 43.96585,
                lon = 28.64305,
            ),
        )

    private fun voteFrame(msgIdHex: String = "1112131415161718"): ByteArray =
        FrameCodec.encode(
            ReportProtocol.buildVoteFrame(
                seed32 = voterSeed,
                msgId = Bytes8.fromHex(msgIdHex),
                createdAt = 1_797_100_010L,
                ttlSec = 600,
                reportId = reportId,
                yes = true,
            ),
        )

    @Test
    fun endpointsAreTheLow6ContractPaths() {
        assertEquals("/device/v1/frames", OrgDeviceSync.PATH_FRAMES)
        assertEquals("/device/v1/reports/active", OrgDeviceSync.PATH_ACTIVE)
    }

    @Test
    fun everyReportFrameKindIsPostableAndNothingElseIs() {
        assertTrue(ReportProtocol.isReportSyncFrame(reportFrame()))
        assertTrue(ReportProtocol.isReportSyncFrame(voteFrame()))
        val resolve = FrameCodec.encode(
            ReportProtocol.buildResolveFrame(
                orgSeed32 = ByteArray(32) { 33 },
                keyId = 1,
                msgId = Bytes8.fromHex("2122232425262728"),
                createdAt = 1_797_100_020L,
                reportId = reportId,
            ),
        )
        assertTrue(ReportProtocol.isReportSyncFrame(resolve))

        // A HEATMAP-kind frame is not a report frame, and a truncated buffer is not a frame.
        assertFalse(ReportProtocol.isReportSyncFrame(ByteArray(40)))
        assertFalse(ReportProtocol.isReportSyncFrame(ByteArray(4)))
        assertNull(ReportProtocol.frameKindByte(ByteArray(10)))
    }

    @Test
    fun idempotencyKeyIsTheFrameMsgId() {
        assertEquals("a1b2c3d4e5f60718", OrgDeviceSync.frameMsgIdHex(reportFrame()))
        assertEquals("1112131415161718", OrgDeviceSync.frameMsgIdHex(voteFrame()))
        assertNull(OrgDeviceSync.frameMsgIdHex(ByteArray(4)))
    }

    @Test
    fun postResponseMapping() {
        val accepted = OrgDeviceSync.parsePostResponse("{\"accepted\":true,\"msg_id\":\"a1b2c3d4e5f60718\"}")
        assertTrue(accepted.accepted)
        assertEquals("a1b2c3d4e5f60718", accepted.msgId)
        assertNull(accepted.reason)

        val rejected = OrgDeviceSync.parsePostResponse("{\"accepted\":false,\"reason\":\"rate_limited\"}")
        assertFalse(rejected.accepted)
        assertEquals("rate_limited", rejected.reason)

        assertEquals("invalid_json", OrgDeviceSync.parsePostResponse("<html>502</html>").reason)
    }

    @Test
    fun activeReportsMappingKeepsSixDecimalStringsAndWireStatus() {
        val body = JSONObject(
            """
            {"server_time":1797100300,
             "reports":[{"report_id":"a1b2c3d4e5f60718","category":1,"lat":"43.965850","lon":"28.643050",
                         "created_at":1797100000,"expires_at":1797101800,"yes":4,"no":1,"status":"escalated"}],
             "frames":["${reportFrame().toLowerHex()}"]}
            """.trimIndent(),
        )
        val response = OrgDeviceSync.parseActiveReports(body)
        assertEquals(1_797_100_300L, response.serverTime)
        assertEquals(1, response.reports.size)
        val item = response.reports.single()
        assertEquals("a1b2c3d4e5f60718", item.reportId)
        assertEquals(1, item.category)
        assertEquals("43.965850", item.lat)
        assertEquals("28.643050", item.lon)
        assertEquals(1_797_100_000L, item.createdAt)
        assertEquals(1_797_101_800L, item.expiresAt)
        assertEquals(4, item.yes)
        assertEquals(1, item.no)
        assertEquals("escalated", item.status)
        assertEquals(1, response.frames.size)
        assertEquals(ReportConstants.KIND_REPORT, ReportProtocol.frameKindByte(response.frames.single()))
    }

    @Test
    fun activeReportsMappingSkipsJunkWithoutFailing() {
        val body = JSONObject(
            """
            {"reports":[{"report_id":"short","category":1},
                        {"report_id":"cccccccccccccccc","category":99,"lat":"1","lon":"1","created_at":1},
                        {"report_id":"dddddddddddddddd","category":2,"lat":"not-a-number","lon":"28.6","created_at":1}],
             "frames":["zzzz","00"]}
            """.trimIndent(),
        )
        val response = OrgDeviceSync.parseActiveReports(body)
        assertTrue(response.reports.isEmpty())
        assertTrue(response.frames.isEmpty())
        assertEquals(0L, response.serverTime)
    }

    @Test
    fun resolvedStatusRoundTripsThroughTheWireName() {
        for (status in ReportStatus.entries) {
            assertEquals(status, ReportStatus.fromWire(status.wireName))
        }
        assertNull(ReportStatus.fromWire("dropped"))
    }
}
