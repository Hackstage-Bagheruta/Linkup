package org.linkup.app.deviceapi

import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameDecodeResult
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import kotlin.math.abs

/**
 * ANNOUNCE-ANDROID: polls `GET /device/v1/announcements?since=<server_time>` on a foreground-gated
 * cadence, strictly validates that each item's `frame_hex` decodes to an organizer announcement
 * `BCAST` (`ALERT` or `STAGE_UPDATE`), and hands the signed raw bytes into [RelayEngine.onReceiveRaw]
 * with `locallyFetched = true`.
 *
 * Security & correctness invariants:
 * - Only `frame_hex` is processed; plaintext JSON `title`/`body` from the server are never trusted.
 * - Non-`BCAST` frames or non-announcement `BcastKind`s (`REPORT`, `VOTE`, `RESOLVE`, `HEATMAP`)
 *   smuggled into `/device/v1/announcements` are rejected BEFORE reaching [RelayEngine].
 * - [RelayEngine] verifies the Ed25519 signature against `OrgKeyStore` (`src_id == SHA-256(pk)[0..8]`),
 *   enforces expiry/clock-skew/dedup, delivers verified announcements to UI/notifications/stage widget,
 *   and queues them at hop-0 for BLE mesh relay.
 * - The `?since=` cursor (`sinceSec`) advances ONLY from the server's `server_time` on `200 OK` and
 *   never regresses (never derived from the handset clock).
 * - Symmetric rate limit (`abs(nowSec - lastPollAttemptSec) < minPollIntervalSec`) prevents polling
 *   storms across clock jumps or rapid foreground transitions.
 */
class AnnouncementPollCoordinator(
    private val fetcher: AnnouncementsFetcher,
    private val onVerifiedFrame: (ByteArray, Long) -> ReceiveOutcome,
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    private val minPollIntervalSec: Long = DEFAULT_MIN_POLL_INTERVAL_SEC,
    initialSinceSec: Long = 0L,
    private val onCursorAdvanced: (Long) -> Unit = {},
) {
    constructor(
        client: AnnouncementsFetcher,
        relayEngine: RelayEngine,
        clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
        minPollIntervalSec: Long = DEFAULT_MIN_POLL_INTERVAL_SEC,
        initialSinceSec: Long = 0L,
        onCursorAdvanced: (Long) -> Unit = {},
    ) : this(
        fetcher = client,
        onVerifiedFrame = { raw, now -> relayEngine.onReceiveRaw(raw, nowSec = now, locallyFetched = true) },
        clockSec = clockSec,
        minPollIntervalSec = minPollIntervalSec,
        initialSinceSec = initialSinceSec,
        onCursorAdvanced = onCursorAdvanced,
    )

    sealed class PollOutcome {
        data object Unconfigured : PollOutcome()
        data object Throttled : PollOutcome()
        data object Unauthorized : PollOutcome()
        data class Failed(val reason: String, val httpStatus: Int = 0) : PollOutcome()
        data class Completed(
            val serverTime: Long,
            val fetched: Int,
            val delivered: Int,
            val duplicate: Int,
            val rejected: Int,
        ) : PollOutcome()
    }

    private val pollLock = Any()

    /** Server-clock cursor passed as `?since=`; updated strictly from `response.serverTime` on 200 OK. */
    @Volatile
    var sinceSec: Long = initialSinceSec.coerceAtLeast(0L)
        private set

    @Volatile
    private var lastPollAttemptSec: Long? = null

    fun poll(force: Boolean = false): PollOutcome = synchronized(pollLock) {
        if (!fetcher.configured) return PollOutcome.Unconfigured

        val nowSec = clockSec()
        val last = lastPollAttemptSec
        if (!force && last != null && abs(nowSec - last) < minPollIntervalSec) {
            return PollOutcome.Throttled
        }
        lastPollAttemptSec = nowSec

        val outcome = fetcher.fetchAnnouncements(sinceSec)
        return when (outcome) {
            AnnouncementsFetchOutcome.Unauthorized -> PollOutcome.Unauthorized
            is AnnouncementsFetchOutcome.Failed -> PollOutcome.Failed(
                reason = outcome.reason,
                httpStatus = outcome.httpStatus,
            )
            is AnnouncementsFetchOutcome.Ok -> processFeed(outcome.response, nowSec)
        }
    }

    private fun processFeed(response: AnnouncementsFeedResponse, nowSec: Long): PollOutcome.Completed {
        var delivered = 0
        var duplicate = 0
        var rejected = 0

        for (item in response.announcements) {
            val rawBytes = decodeStrictHex(item.frameHex)
            if (rawBytes == null) {
                rejected += 1
                continue
            }
            val decoded = FrameCodec.decode(rawBytes)
            if (decoded !is FrameDecodeResult.Ok ||
                decoded.frame.type != FrameType.BCAST ||
                decoded.frame.bcastKind !in ALLOWED_ANNOUNCEMENT_KINDS
            ) {
                rejected += 1
                continue
            }
            when (val rx = onVerifiedFrame(rawBytes, nowSec)) {
                is ReceiveOutcome.Deliver, is ReceiveOutcome.DeliverAndRelay -> delivered += 1
                is ReceiveOutcome.Drop -> {
                    if (rx.reason == DropReason.DUPLICATE) {
                        duplicate += 1
                    } else {
                        rejected += 1
                    }
                }
                is ReceiveOutcome.Relay -> rejected += 1
            }
        }

        val nextSince = maxOf(sinceSec, response.serverTime)
        if (nextSince > sinceSec) {
            sinceSec = nextSince
            onCursorAdvanced(nextSince)
        }

        return PollOutcome.Completed(
            serverTime = response.serverTime,
            fetched = response.announcements.size,
            delivered = delivered,
            duplicate = duplicate,
            rejected = rejected,
        )
    }

    companion object {
        const val DEFAULT_MIN_POLL_INTERVAL_SEC = 60L

        /** Only organizer announcement BCAST kinds may enter via `/device/v1/announcements`. */
        val ALLOWED_ANNOUNCEMENT_KINDS: Set<BcastKind> = setOf(
            BcastKind.ALERT,
            BcastKind.STAGE_UPDATE,
        )

        /** Strict hex decoder: accepts even-length ASCII hex only (no whitespace, non-empty). */
        internal fun decodeStrictHex(hex: String): ByteArray? {
            if (hex.isEmpty() || hex.length % 2 != 0) return null
            val out = ByteArray(hex.length / 2)
            for (i in out.indices) {
                val hi = hexNibble(hex[i * 2])
                val lo = hexNibble(hex[i * 2 + 1])
                if (hi < 0 || lo < 0) return null
                out[i] = ((hi shl 4) or lo).toByte()
            }
            return out
        }

        private fun hexNibble(c: Char): Int = when (c) {
            in '0'..'9' -> c - '0'
            in 'a'..'f' -> c - 'a' + 10
            in 'A'..'F' -> c - 'A' + 10
            else -> -1
        }
    }
}
