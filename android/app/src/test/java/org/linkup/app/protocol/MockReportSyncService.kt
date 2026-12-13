package org.linkup.app.protocol

import org.json.JSONArray
import org.json.JSONObject
import java.util.Locale

/**
 * AUDIT-7 (1a72fe0d): moved out of `src/main` (was the tail of `ReportProtocol.kt`) so the release build
 * carries no mock report server. Test sourceset only; the production contract is `ReportSyncService`.
 * Pure local mock implementing §6 JSON/frame contract for unit tests (zero network, zero secrets).
 */
class MockReportSyncService(
    private val orgKeys: Map<Int, ByteArray>,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
) : ReportSyncService {
    private val store = ReportStore()
    private val storedFrames = LinkedHashMap<String, ByteArray>()

    @Synchronized
    override fun postFrame(frame: ByteArray): PostFrameResponse {
        return when (val decoded = ReportProtocol.decodeFrame(frame, orgKeys)) {
            is ReportDecodeResult.Error -> PostFrameResponse(accepted = false, reason = decoded.reason)
            is ReportDecodeResult.Ok -> {
                val ev = decoded.event
                storedFrames.putIfAbsent(ev.msgId, frame.copyOf())
                store.apply(ev)
                PostFrameResponse(accepted = true, msgId = ev.msgId)
            }
        }
    }

    @Synchronized
    override fun fetchActive(sinceUnixSec: Long): ActiveReportsResponse {
        val now = clockSec()
        val items = store.visibleReports(now)
            .filter { it.createdAt >= sinceUnixSec }
            .map { r ->
                ServerReportItem(
                    reportId = r.id,
                    category = r.category.code,
                    lat = String.format(Locale.US, "%.6f", r.lat),
                    lon = String.format(Locale.US, "%.6f", r.lon),
                    createdAt = r.createdAt,
                    expiresAt = r.expiresAt,
                    yes = r.yes,
                    no = r.no,
                    status = r.status.wireName,
                )
            }
        return ActiveReportsResponse(
            serverTime = now,
            reports = items,
            frames = storedFrames.values.map { it.copyOf() },
        )
    }

    fun encodeGetActiveJson(sinceUnixSec: Long): String {
        val resp = fetchActive(sinceUnixSec)
        val root = JSONObject()
        root.put("server_time", resp.serverTime)
        val repArr = JSONArray()
        for (r in resp.reports) {
            repArr.put(
                JSONObject()
                    .put("report_id", r.reportId)
                    .put("category", r.category)
                    .put("lat", r.lat)
                    .put("lon", r.lon)
                    .put("created_at", r.createdAt)
                    .put("expires_at", r.expiresAt)
                    .put("yes", r.yes)
                    .put("no", r.no)
                    .put("status", r.status)
            )
        }
        root.put("reports", repArr)
        val frameArr = JSONArray()
        for (f in resp.frames) frameArr.put(f.toLowerHex())
        root.put("frames", frameArr)
        return root.toString()
    }
}
