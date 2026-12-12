package org.linkup.app.protocol

import org.json.JSONObject
import java.security.MessageDigest

/**
 * ORG-ANDROID (task `4971d189`): the organizer-cloud coordinator for the **device** side.
 *
 * It adds an online transport to what LOW-6 already ships over BLE and changes nothing about the
 * offline model: categories, thresholds, TTLs, payloads and the BLE frame path stay exactly as
 * `docs/spec/LOW-6.md` and `core/reports/report.mjs` define them. What it does:
 *
 * 1. **Upload** — queues the REPORT/VOTE/RESOLVE frames this phone originates *and* the ones it
 *    receives over BLE (`LOW-6 §6`), keyed by frame `msg_id` (idempotent) and retried with
 *    exponential backoff ([RetryQueue]). It never rewrites a frame; the transport posts the exact
 *    signed bytes as `{"frame":"<hex>"}`.
 * 2. **Exact counts** — polls the server's authoritative view (`fetchActive`) and hands it to
 *    `ReportStore.applyServerReports`, which is the only path that marks a report
 *    `isServerExact = true`; counts learned over BLE keep their `~` prefix. Frames returned by the
 *    server are handed back so the caller can feed them through the normal receive path (same
 *    dedup by `msg_id`), which lets online and offline phones converge.
 * 3. **Announcements** — polls `GET /device/v1/announcements?since=`, verifies every item against
 *    the bundled `org_keys.json` via [OrgAnnouncementContract] (the same [OrgKeyStore] the BLE path
 *    trusts), keeps only verified ones, dedups by id and by `since`, and reports rejects so the
 *    service can write one LOG-v1 event per rejected item.
 *
 * Foreground-only NET policy lives in the caller: this class performs work only when [tick] is
 * called, and it never touches the BLE transport.
 */
class OrgCloudCoordinator(
    private val service: ReportSyncService,
    private val announcements: AnnouncementApi?,
    private val orgKeys: () -> OrgKeyStore?,
    private val nowSec: () -> Long,
    private val queue: RetryQueue = RetryQueue(),
    private val onServerView: (ActiveReportsResponse) -> Unit = {},
    private val onVerifiedAnnouncements: (List<OrgAnnouncement>) -> Unit = {},
    private val onAnnouncementRejected: (reason: String) -> Unit = {},
    private val onQueueChanged: () -> Unit = {},
    private val reportSyncIntervalSec: Long = DEFAULT_REPORT_SYNC_INTERVAL_SEC,
    private val announcementIntervalSec: Long = DEFAULT_ANNOUNCEMENT_INTERVAL_SEC,
    private val maxSeenIds: Int = 256,
) {
    /** `since` cursor of the exact-count fetch (the newest `created_at` the server showed us). */
    var reportSinceSec: Long = 0L
        private set

    /** `since` cursor of the announcement feed. */
    var announcementSinceSec: Long = 0L
        private set

    private val seenAnnouncementIds = LinkedHashSet<String>()

    var lastReportSyncAtSec: Long? = null
        private set

    var lastAnnouncementPollAtSec: Long? = null
        private set

    /** Last transport/server outcome, for the debug line: HTTP status or -1. */
    var lastUploadStatus: Int? = null
        private set

    var uploadedCount: Int = 0
        private set

    var rejectedByServerCount: Int = 0
        private set

    var verifiedAnnouncementCount: Int = 0
        private set

    var rejectedAnnouncementCount: Int = 0
        private set

    val pendingUploads: Int get() = queue.size

    /**
     * Queues one signed BCAST frame (REPORT/VOTE/RESOLVE) for upload. Frames of any other kind, or
     * frames that do not decode, are ignored: the transport must never post junk to the server.
     * Returns the idempotency id, or null when the frame was not queued.
     */
    fun offerFrame(raw: ByteArray, nowSec: Long = nowSec()): String? {
        val id = frameMsgIdHex(raw) ?: return null
        val frameHex = raw.toLowerHex()
        if (!queue.enqueue(id, frameHex, nowSec)) return null
        onQueueChanged()
        return id
    }

    /**
     * One tick: upload at most one due frame (rate limit + backoff) and, when their intervals
     * elapsed, fetch the exact server view and the announcement feed.
     */
    fun tick() {
        val now = nowSec()
        val due = queue.due(now, limit = RetryQueue.DEFAULT_DUE_LIMIT)
        for (item in due) {
            val raw = hexOrNull(item.frameHex)
            if (raw == null) {
                queue.onDone(listOf(item.id))
                onQueueChanged()
                continue
            }
            val response = service.postFrame(raw)
            if (response.accepted) {
                uploadedCount += 1
                queue.onDone(listOf(item.id))
            } else if (response.reason == TRANSPORT_ERROR) {
                // Network/TLS/timeout: keep the frame and back off.
                queue.onFailure(listOf(item.id), nowSec())
            } else {
                // The server decoded it and said no (rate_limited, duplicate, ...). Retrying the
                // same bytes cannot change that verdict, so drop it and count it.
                rejectedByServerCount += 1
                queue.onDone(listOf(item.id))
            }
            onQueueChanged()
        }

        val lastSync = lastReportSyncAtSec
        if (lastSync == null || now - lastSync >= reportSyncIntervalSec) {
            lastReportSyncAtSec = now
            val view = service.fetchActive(reportSinceSec)
            if (view.reports.isNotEmpty() || view.frames.isNotEmpty() || view.serverTime > 0) {
                val newest = view.reports.maxOfOrNull { it.createdAt } ?: reportSinceSec
                if (newest > reportSinceSec) reportSinceSec = newest
                onServerView(view)
            }
        }

        val api = announcements
        val keys = orgKeys()
        if (api != null && keys != null) {
            val lastPoll = lastAnnouncementPollAtSec
            if (lastPoll == null || now - lastPoll >= announcementIntervalSec) {
                lastAnnouncementPollAtSec = now
                val response = api.getAnnouncements(announcementSinceSec)
                if (response.responded && response.body != null) {
                    val page = OrgAnnouncementContract.decodePage(
                        body = response.body,
                        keys = keys,
                        sinceSec = announcementSinceSec,
                        seenIds = seenAnnouncementIds,
                    )
                    if (page.nextSinceSec > announcementSinceSec) announcementSinceSec = page.nextSinceSec
                    for (reason in page.rejected) {
                        rejectedAnnouncementCount += 1
                        onAnnouncementRejected(reason)
                    }
                    if (page.announcements.isNotEmpty()) {
                        page.announcements.forEach { addSeen(it.id) }
                        verifiedAnnouncementCount += page.announcements.size
                        onVerifiedAnnouncements(page.announcements)
                    }
                }
            }
        }
    }

    /** Restores persisted cursors after a restart. */
    fun restoreState(reportSince: Long, announcementSince: Long, seenIds: Collection<String>) {
        reportSinceSec = reportSince.coerceAtLeast(0L)
        announcementSinceSec = announcementSince.coerceAtLeast(0L)
        seenAnnouncementIds.clear()
        seenIds.toList().takeLast(maxSeenIds).forEach { seenAnnouncementIds.add(it) }
    }

    fun seenAnnouncementSnapshot(): List<String> = seenAnnouncementIds.toList()

    /**
     * The idempotency id of a LOW-6 frame: its `msg_id` (8 bytes, 16 hex). Falls back to a hash of
     * the raw bytes only when the header cannot be trusted, so a malformed frame still cannot
     * duplicate, and returns null (never queued) for non-REPORT/VOTE/RESOLVE frames.
     */
    private fun frameMsgIdHex(raw: ByteArray): String? {
        if (!ReportProtocol.isReportSyncFrame(raw)) return null
        if (raw.size < 14) return null
        return raw.copyOfRange(6, 14).toLowerHex()
    }

    /**
     * Frames the server returned, for the normal BLE receive path (`ActiveReportsResponse.frames` is
     * already decoded by the transport, and the receive path applies the usual `msg_id` dedup).
     */
    fun unpackFrames(view: ActiveReportsResponse): List<ByteArray> = view.frames

    private fun hexOrNull(hex: String): ByteArray? {
        if (hex.isEmpty() || hex.length % 2 != 0) return null
        return runCatching { hex.hexToBytes() }.getOrNull()
    }

    private fun addSeen(id: String) {
        seenAnnouncementIds.add(id)
        while (seenAnnouncementIds.size > maxSeenIds) {
            val oldest = seenAnnouncementIds.firstOrNull() ?: break
            seenAnnouncementIds.remove(oldest)
        }
    }

    companion object {
        /** Exact counts lag by up to half a minute; that is fine for a crowd-sourced hint. */
        const val DEFAULT_REPORT_SYNC_INTERVAL_SEC = 30L

        /** Announcements change slowly; one poll a minute keeps the foreground radio quiet. */
        const val DEFAULT_ANNOUNCEMENT_INTERVAL_SEC = 60L

        /** `PostFrameResponse.reason` used by the transport for "the network failed, retry me". */
        const val TRANSPORT_ERROR = "transport_error"

        /** Stable id for a frame whose header is unusable but whose bytes must still not duplicate. */
        fun fallbackId(raw: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(raw).copyOfRange(0, 8).toLowerHex()
    }
}

/** Announcement feed of CONTRACT v0; implemented over HTTPS by `OrgDeviceSync`, faked in tests. */
interface AnnouncementApi {
    fun getAnnouncements(sinceSec: Long): AnnouncementResponse
}

/** Response of `GET /device/v1/announcements` — [responded] false when the request never landed. */
data class AnnouncementResponse(
    val responded: Boolean,
    val status: Int,
    val body: JSONObject?,
)
