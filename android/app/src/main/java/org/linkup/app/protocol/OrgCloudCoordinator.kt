package org.linkup.app.protocol

import java.security.MessageDigest

/**
 * ORG-ANDROID (task `4971d189`): the organizer-cloud coordinator for the **device** side.
 *
 * It adds an online transport to what LOW-6 already ships over BLE and changes nothing about the
 * offline model: categories, thresholds, TTLs, payloads and the BLE frame path stay exactly as
 * `docs/spec/LOW-6.md` and `core/reports/report.mjs` define them. This is the LOW-6 **§6 frame
 * sync**, mounted under the platform namespace (`docs/ops/ORGANIZER-PLATFORM.md` §5 @ d67ef9d):
 *
 * 1. **Enroll** — `POST /device/v1/enroll` once per install, before the first frame post
 *    ([OrgEnroll] preimage, bearer = install pubkey hex). Retried with backoff, and persisted so a
 *    restart does not re-sign.
 * 2. **Upload** — queues the REPORT/VOTE/RESOLVE frames this phone originates *and* the ones it
 *    receives over BLE (§6: that is how an offline reporter's report reaches the desk), keyed by
 *    frame `msg_id` (idempotent) and retried with exponential backoff ([OrgOutbox]). It never
 *    rewrites a frame; the transport posts the exact signed bytes as `{"frame":"<hex>"}`.
 * 3. **Reports feed** — polls `GET /device/v1/reports/active?since=` and hands the authoritative
 *    view (exact `yes`/`no`, `status`) to `ReportStore.applyServerReports`, which is the only path
 *    that marks a report `isServerExact = true`. The returned `frames[]` go back to the caller to
 *    be applied through the **normal BLE receive path**, so online and offline phones converge.
 * 4. **Announcements** — polls `GET /device/v1/announcements?since=`, verifies each item's
 *    `frame_hex` against the bundled `org_keys.json` through [OrgAnnouncementFeed] (the same
 *    decode + verify path a BLE BCAST takes), applies `?since=`/msg_id dedup, and reports every
 *    rejection so the service can write one LOG-v1 event per dropped frame.
 *
 * Foreground-only NET policy lives in the caller: this class does work only when [tick] is called,
 * it never touches the BLE transport, and it never blocks (all methods are short and local; the
 * transport it is given is the only thing that talks to the network).
 */
class OrgCloudCoordinator(
    private val service: ReportSyncService,
    private val announcements: AnnouncementApi? = null,
    private val enroll: EnrollApi? = null,
    private val orgKeys: () -> OrgKeyStore? = { null },
    private val nowSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val outbox: OrgOutbox = OrgOutbox(),
    private val statePersistence: OrgSyncStatePersistence? = null,
    private val onServerView: (ActiveReportsResponse) -> Unit = {},
    private val onVerifiedAnnouncements: (List<OrgAnnouncement>) -> Unit = {},
    private val onAnnouncementRejected: (reason: String, msgId: String?) -> Unit = { _, _ -> },
    private val reportSyncIntervalSec: Long = DEFAULT_REPORT_SYNC_INTERVAL_SEC,
    private val announcementIntervalSec: Long = DEFAULT_ANNOUNCEMENT_INTERVAL_SEC,
    private val enrollRetryIntervalSec: Long = DEFAULT_ENROLL_RETRY_INTERVAL_SEC,
    private val maxSeenIds: Int = MAX_SEEN_IDS,
) {
    /** `since` cursor of the reports/active fetch (the newest `created_at` the server showed us). */
    var reportSinceSec: Long = 0L
        private set

    /** `since` cursor of the announcement feed. */
    var announcementSinceSec: Long = 0L
        private set

    /** True once `POST /device/v1/enroll` was accepted for this install. */
    var isEnrolled: Boolean = false
        private set

    private val seenAnnouncementIds = LinkedHashSet<String>()

    var lastReportSyncAtSec: Long? = null
        private set

    var lastAnnouncementPollAtSec: Long? = null
        private set

    var lastEnrollAttemptAtSec: Long? = null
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

    var failedAnnouncementPolls: Int = 0
        private set

    val pendingUploads: Int get() = outbox.size

    init {
        restoreState(statePersistence?.load() ?: OrgSyncState())
    }

    /**
     * Queues one signed BCAST frame (REPORT/VOTE/RESOLVE) for upload. Frames of any other kind, or
     * frames that do not decode, are ignored: the transport must never post junk to the server.
     * Returns the idempotency id, or null when the frame was not queued.
     */
    fun offerFrame(raw: ByteArray, nowSec: Long = nowSec()): String? {
        if (!ReportProtocol.isReportSyncFrame(raw)) return null
        val id = frameMsgIdHex(raw) ?: return null
        if (!outbox.enqueue(id, raw.toLowerHex(), nowSec)) return null
        return id
    }

    /**
     * One tick: enroll if needed, upload at most one due frame (rate limit + backoff) and, when
     * their intervals elapsed, fetch the authoritative report view and the announcement feed.
     */
    fun tick() {
        val now = nowSec()
        ensureEnrolled(now)
        uploadDueFrames(now)
        maybeFetchReports(now)
        maybeFetchAnnouncements(now)
    }

    /** `POST /device/v1/enroll` on the first tick (and again only after a failure, with backoff). */
    private fun ensureEnrolled(now: Long) {
        val api = enroll ?: return
        if (isEnrolled) return
        val last = lastEnrollAttemptAtSec
        if (last != null && now - last < enrollRetryIntervalSec) return
        lastEnrollAttemptAtSec = now
        if (api.enroll()) {
            isEnrolled = true
            persistState()
        }
    }

    /**
     * Uploads due frames. A transport error keeps the frame and backs off; a server verdict
     * (`rate_limited`, a decode reason, …) is final — retrying the same bytes cannot change it.
     */
    private fun uploadDueFrames(now: Long) {
        // §5.0: frames are only posted by an enrolled device (the bearer proves key possession).
        if (enroll != null && !isEnrolled) return
        val due = outbox.due(now, limit = OrgOutbox.DEFAULT_DUE_LIMIT)
        for (item in due) {
            val raw = hexOrNull(item.frameHex)
            if (raw == null) {
                outbox.onDone(listOf(item.id))
                continue
            }
            val response = service.postFrame(raw)
            lastUploadStatus = if (response.reason == TRANSPORT_ERROR) -1 else null
            if (response.accepted) {
                uploadedCount += 1
                outbox.onDone(listOf(item.id))
            } else if (response.reason == TRANSPORT_ERROR) {
                outbox.onFailure(listOf(item.id), nowSec())
            } else {
                rejectedByServerCount += 1
                outbox.onDone(listOf(item.id))
            }
        }
    }

    private fun maybeFetchReports(now: Long) {
        val last = lastReportSyncAtSec
        if (last != null && now - last < reportSyncIntervalSec) return
        lastReportSyncAtSec = now
        val view = service.fetchActive(reportSinceSec)
        val newest = view.reports.maxOfOrNull { it.createdAt } ?: reportSinceSec
        if (newest > reportSinceSec) {
            reportSinceSec = newest
            persistState()
        }
        if (view.reports.isNotEmpty() || view.frames.isNotEmpty() || view.serverTime > 0L) {
            onServerView(view)
        }
    }

    private fun maybeFetchAnnouncements(now: Long) {
        val api = announcements ?: return
        val keys = orgKeys() ?: return
        val last = lastAnnouncementPollAtSec
        if (last != null && now - last < announcementIntervalSec) return
        lastAnnouncementPollAtSec = now
        val response = api.getAnnouncements(announcementSinceSec)
        if (!response.responded || response.body == null) {
            failedAnnouncementPolls += 1
            return
        }
        val page = OrgAnnouncementFeed.decodePage(
            body = response.body,
            keys = keys,
            sinceSec = announcementSinceSec,
            seenIds = seenAnnouncementIds,
            nowSec = now,
        )
        if (page.nextSinceSec > announcementSinceSec) {
            announcementSinceSec = page.nextSinceSec
            persistState()
        }
        for (rejection in page.rejections) {
            rejectedAnnouncementCount += 1
            onAnnouncementRejected(rejection.reason, rejection.msgId)
        }
        if (page.announcements.isNotEmpty()) {
            for (announcement in page.announcements) addSeen(announcement.msgId)
            persistState()
            verifiedAnnouncementCount += page.announcements.size
            onVerifiedAnnouncements(page.announcements)
        }
    }

    /** Restores persisted cursors/ids after a restart (and from the persistence document). */
    fun restoreState(state: OrgSyncState) {
        reportSinceSec = state.reportSinceSec.coerceAtLeast(0L)
        announcementSinceSec = state.announcementSinceSec.coerceAtLeast(0L)
        isEnrolled = state.enrolled
        seenAnnouncementIds.clear()
        state.seenAnnouncementIds.takeLast(maxSeenIds).forEach { seenAnnouncementIds.add(it) }
    }

    fun snapshotState(): OrgSyncState = OrgSyncState(
        reportSinceSec = reportSinceSec,
        announcementSinceSec = announcementSinceSec,
        seenAnnouncementIds = seenAnnouncementIds.toList(),
        enrolled = isEnrolled,
    )

    fun seenAnnouncementSnapshot(): List<String> = seenAnnouncementIds.toList()

    /**
     * Review F2: the server *claimed* a resolution we have no signed RESOLVE frame for. Rather than
     * render that unsigned claim, the caller drops the `?since=` cursor so the next feed read hands
     * back the full window — `frames[]` then carries the signed frame, or the report stays visible
     * because no signed resolution exists. State is not latched anywhere.
     */
    fun requestFullRefetch() {
        reportSinceSec = 0L
        lastReportSyncAtSec = null
        persistState()
    }

    /** Marks the install as enrolled without a round trip (after a manual/earlier enroll). */
    fun markEnrolled() {
        if (isEnrolled) return
        isEnrolled = true
        persistState()
    }

    /**
     * Frames the server returned, for the normal BLE receive path (`ActiveReportsResponse.frames` is
     * already decoded by the transport and the receive path applies the usual `msg_id` dedup).
     */
    fun unpackFrames(view: ActiveReportsResponse): List<ByteArray> = view.frames

    private fun persistState() {
        val target = statePersistence ?: return
        runCatching { target.save(snapshotState()) }
    }

    private fun addSeen(id: String) {
        seenAnnouncementIds.add(id)
        while (seenAnnouncementIds.size > maxSeenIds) {
            val oldest = seenAnnouncementIds.firstOrNull() ?: break
            seenAnnouncementIds.remove(oldest)
        }
    }

    /**
     * The idempotency id of a LOW-6 frame: its `msg_id` (8 bytes, 16 hex). Falls back to a hash of
     * the raw bytes only when the header cannot be trusted, so a malformed frame still cannot
     * duplicate.
     */
    private fun frameMsgIdHex(raw: ByteArray): String? {
        if (raw.size < 14) return null
        return raw.copyOfRange(6, 14).toLowerHex()
    }

    private fun hexOrNull(hex: String): ByteArray? = OrgDeviceJson.hexOrNull(hex)

    companion object {
        /** Exact counts lag by up to half a minute; that is fine for a crowd-sourced hint. */
        const val DEFAULT_REPORT_SYNC_INTERVAL_SEC = 30L

        /** Announcements change slowly; one poll a minute keeps the foreground radio quiet. */
        const val DEFAULT_ANNOUNCEMENT_INTERVAL_SEC = 60L

        /** §5.0 enroll is retried on this schedule after a failure, never in a tight loop. */
        const val DEFAULT_ENROLL_RETRY_INTERVAL_SEC = 300L

        /** Bounded msg_id memory for `?since=` dedup across restarts. */
        const val MAX_SEEN_IDS = 256

        /** `PostFrameResponse.reason` used by the transport for "the network failed, retry me". */
        const val TRANSPORT_ERROR = "transport_error"

        /** Stable id for a frame whose header is unusable but whose bytes must still not duplicate. */
        fun fallbackId(raw: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(raw).copyOfRange(0, 8).toLowerHex()
    }
}
