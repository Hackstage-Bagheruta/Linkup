package org.linkup.app.deviceapi

import android.content.Context
import org.linkup.app.protocol.ActiveReportsResponse
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.ReportDecodeResult
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportStatus
import org.linkup.app.protocol.ReportStore
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.uplink.UplinkConfig
import org.linkup.app.uplink.UplinkOptIn

/**
 * DEVICE-API: the gate and the one place that glues [ReportSyncQueue] + [DeviceApiClient] together.
 *
 * The gate copies the crowd uplink exactly (`UplinkOptIn` + [UplinkConfig]): **off unless the user said
 * yes**, and nothing at all happens in a build without a usable HTTPS origin. Turning it off stops
 * traffic but never deletes queued frames — a report captured while sharing was on is still delivered
 * if the user turns it back on, and BLE never depends on either.
 */
object ReportSyncSettings {

    /**
     * True only when this build carries an HTTPS origin AND the user opted in ("Share my reports with
     * organizers"). Used both for the settings switch (show/hide) and for every sync decision.
     */
    fun isEnabled(context: Context): Boolean =
        UplinkConfig.isConfigured && UplinkOptIn.isReportSyncEnabled(context)

    /** True when the switch should be offered at all: a build with no backend has nothing to offer. */
    val isOffered: Boolean get() = UplinkConfig.isConfigured
}

/**
 * The sync coordinator: captures frames, drains the queue and folds the server's exact state back into
 * the local [ReportStore].
 *
 * It is deliberately free of Android plumbing except for the store it is handed, so a JVM test drives a
 * real queue + real client + fake transport, and the service only decides *when* to call it.
 */
class ReportSyncCoordinator(
    val queue: ReportSyncQueue,
    val client: DeviceApiClient,
    private val now: () -> Long = { System.currentTimeMillis() / 1000L },
) {

    /**
     * Queue a frame this phone originated (its own REPORT / VOTE) or carried as a relay.
     *
     * Returns false when it was already queued. The write is durable before this returns — that is the
     * "never lose a captured frame" promise — and it is one small file, so the BLE path that just
     * captured the report is not held up by the network or by the backlog size.
     */
    fun capture(frame: LinkUpFrame): Boolean =
        queue.enqueue(frame.msgId.toHex(), FrameCodec.encode(frame), now())

    /**
     * Whether a frame received over BLE should be posted too.
     *
     * LOW-6 §6 says clients post "the frames it originates and the frames it receives over BLE", and
     * `server/org/server.mjs` enforces identity isolation on exactly that basis: a frame is postable by
     * this install when it is self-signed by this install's key, or when this install's `src_id` appears
     * in the frame's hop trace (evidence of carriage). Posting anything else earns a `403
     * frame_not_owned`, so this predicate is the server's rule, not a client convenience.
     */
    fun shouldPostRelayedFrame(frame: LinkUpFrame, ownSrcIdHex: String): Boolean {
        if (frame.payload.isEmpty()) return false
        val kind = frame.payload[1]
        if (kind != BleSpec.BCAST_KIND_REPORT && kind != BleSpec.BCAST_KIND_VOTE) {
            // RESOLVE is organizer-signed: the server refuses it over HTTP (403 resolve_not_allowed), and
            // a phone must not try. Announcements have their own route.
            return false
        }
        if (frame.srcId.toHex().equals(ownSrcIdHex, ignoreCase = true)) return true
        return frame.hopTrace.any { it.toHex().equals(ownSrcIdHex, ignoreCase = true) }
    }

    /** One queue pass. Safe to call from any background thread; re-entrant calls return immediately. */
    fun drain(): DrainResult = queue.drain(client, now())

    /**
     * `GET /device/v1/reports/active` and fold the answer into [store]:
     *
     *  - every `reports[]` row becomes the EXACT state for that `report_id` (server counts, no "~");
     *  - every `frames[]` entry is treated exactly as a BLE frame — decoded, signature-verified against
     *    the organizer key table and deduped by `msg_id` by [ReportStore] — so an online phone and an
     *    offline one converge, and a RESOLVE the desk emitted actually closes the dot.
     *
     * Returns the number of frames applied, or null when the fetch failed (nothing is changed then).
     */
    fun pullActive(store: ReportStore, orgKeys: Map<Int, ByteArray>, sinceUnixSec: Long = 0L): Int? {
        if (!client.configured) return null
        val outcome = client.fetchActiveDetailed(sinceUnixSec)
        if (outcome !is ActiveFetchOutcome.Ok) return null
        return applyActive(outcome.response, store, orgKeys)
    }

    /** The pure half of [pullActive]: no I/O, so tests assert the fold without a socket. */
    fun applyActive(response: ActiveReportsResponse, store: ReportStore, orgKeys: Map<Int, ByteArray>): Int {
        var applied = 0
        for (frame in response.frames) {
            val decoded = ReportProtocol.decodeFrame(frame, orgKeys)
            if (decoded !is ReportDecodeResult.Ok) continue
            store.apply(decoded.event)
            applied++
        }
        for (report in response.reports) {
            val status = ReportStatus.entries.firstOrNull { it.wireName == report.status } ?: continue
            store.applyServerCounts(
                reportId = report.reportId,
                yes = report.yes,
                no = report.no,
                status = status,
                expiresAtSec = report.expiresAt,
            )
        }
        return applied
    }

    /** 401 means the install is not enrolled here; ask once, and let the next drain use the answer. */
    fun enrollIfNeeded(): Boolean = client.isEnrolled || client.enroll() != null

    /**
     * `GET /device/v1/announcements` and hand back the signed frames, newest first.
     *
     * The caller feeds each frame through the same verified path a radio copy takes
     * (`handleIncomingFrame`), so an announcement that arrives over the internet is signature-checked
     * against the organizer key table and deduped by `msg_id` before it can reach the UI. Returns null
     * when the fetch failed, and an empty list when the server simply has nothing new.
     */
    fun pullAnnouncementFrames(sinceUnixSec: Long): List<ByteArray>? {
        if (!client.configured) return null
        val outcome = client.fetchAnnouncementsDetailed(sinceUnixSec)
        if (outcome !is AnnouncementsFetchOutcome.Ok) return null
        return outcome.response.announcements.mapNotNull { runCatching { it.frameHex.hexToBytes() }.getOrNull() }
    }
}
