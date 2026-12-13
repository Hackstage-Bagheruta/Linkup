package org.linkup.app.protocol

/**
 * ANNOUNCE-PENDING-KEYS: a signed organizer announcement (ALERT / STAGE_UPDATE) whose `key_id` this phone
 * does not have yet is **held**, not shown and not forgotten, and is re-verified through the ordinary receive
 * path the moment the key arrives.
 *
 * This is the Android port of `ios/LinkUp/Protocol/OrganizerFrameKeyWaitlist.swift`, and both express the rule
 * that `core/announce/ingest.mjs` states once for the two arrival paths (`INGEST_OUTCOME.pending`): "an
 * announcement that arrives before the keys are fetched must be re-verified once keys arrive rather than shown
 * optimistically". Before this type, [RelayEngine.onReceiveRaw] answered [DropReason.UNKNOWN_KEY] — correct,
 * but final: the supervisor's alert was lost even though the only thing missing was the key. At a festival
 * that is the phone that just walked into range of a friend: the announcement that should have appeared never
 * appeared, with no error anywhere.
 *
 * Three rules this type exists to keep, none of which needs a wire change:
 *
 * 1. **Holding is not trusting.** A held frame is invisible: it is not in `deliveredBroadcasts`, raises no
 *    notification, and counts as nothing delivered. Waiting for a key can only end in *verification*, so a
 *    peer that forwards a frame it cannot verify gains nothing by making this phone wait.
 * 2. **One receive path.** Nothing here verifies anything. A held frame goes back into
 *    [RelayEngine.onReceiveRaw] as its original bytes, so it is judged by exactly the same codec, organizer
 *    key table, expiry/skew and dedup set as a radio copy delivered a moment earlier.
 * 3. **Bounded in two dimensions.** A hard [cap] on how many frames may wait (an announcement flood must not
 *    grow this without limit — the oldest wait goes) *and* an age bound ([maxAgeSec]) so a frame cannot be
 *    resurrected hours later: past its own `expires_at`, or past its waiting budget, it is refused rather
 *    than delivered. Neither bound ever displays anything.
 *
 * [`key_id`]: the first payload byte of a BCAST frame, SPEC §5.3/§7.1.
 */
class PendingAnnouncementWaitlist(
    private val clockSec: () -> Long = { System.currentTimeMillis() / 1000L },
    /** Hard cap on simultaneously held frames. See [DEFAULT_CAP]. */
    val cap: Int = DEFAULT_CAP,
    /** How long one frame may wait for its key before it is refused. See [DEFAULT_MAX_AGE_SEC]. */
    val maxAgeSec: Long = DEFAULT_MAX_AGE_SEC,
) {
    /**
     * One held announcement: the raw bytes (the only thing re-verified) plus the bookkeeping the age bound and
     * the diagnostics need.
     *
     * [locallyFetched] is kept so a re-verified HTTP row is still recognised as *not a hop* (§6.1 step 7): a
     * frame that waited for a key over HTTP must not spend hop budget when it finally verifies.
     */
    class Held(
        val rawFrame: ByteArray,
        val keyId: Int,
        val msgId: Bytes8,
        val heldAtSec: Long,
        val expiresAtSec: Long,
        val locallyFetched: Boolean,
    ) {
        /** True once this wait has outlived [maxAgeSec] or the frame's own lifetime. */
        fun isStale(nowSec: Long, maxAgeSec: Long): Boolean =
            nowSec > expiresAtSec || nowSec - heldAtSec > maxAgeSec

        override fun toString(): String =
            "Held(keyId=$keyId, msg=${msgId.shortHex()}, heldAt=$heldAtSec, expiresAt=$expiresAtSec)"
    }

    /** Insertion order is arrival order, so the oldest wait is always the first key (§6.2 eviction shape). */
    private val entries = LinkedHashMap<Bytes8, Held>()

    /** Number of frames currently waiting. Diagnostics only; this is never a display count. */
    @get:Synchronized
    val count: Int get() = entries.size

    /** The held frames, oldest first (for tests and the debug log). */
    @Synchronized
    fun frames(): List<Held> = entries.values.toList()

    @Synchronized
    fun isEmpty(): Boolean = entries.isEmpty()

    /**
     * Holds [entry] for a later re-verification.
     *
     * A frame is identified by its `msg_id`: the same announcement fetched over HTTP and relayed over BLE is
     * **one** wait, not two, and re-verifying it twice would be two chances to deliver it twice. The first copy
     * seen keeps its bytes.
     *
     * @return `true` when the frame was newly held, `false` when it was already waiting (or unusable).
     */
    @Synchronized
    fun hold(entry: Held): Boolean {
        if (entry.rawFrame.isEmpty() || entry.rawFrame.size > BleSpec.MAX_FRAME_SIZE) return false
        pruneLocked(clockSec())
        if (entries.containsKey(entry.msgId)) return false
        if (entries.size >= cap) {
            // Bounded: the oldest wait goes. Nothing is displayed either way.
            val oldest = entries.keys.firstOrNull()
            if (oldest != null) entries.remove(oldest)
        }
        entries[entry.msgId] = entry
        return true
    }

    /**
     * Removes and returns every held frame, oldest first.
     *
     * The caller is expected to hand each one back to the ordinary receive path; whatever that path parks
     * again reappears in this waitlist, in order, because the frames are processed oldest first.
     */
    @Synchronized
    fun takeAll(): List<Held> {
        if (entries.isEmpty()) return emptyList()
        val snapshot = entries.values.toList()
        entries.clear()
        return snapshot
    }

    /** True when a frame with this `msg_id` is waiting right now. */
    @Synchronized
    fun contains(msgId: Bytes8): Boolean = entries.containsKey(msgId)

    /** Drops one held frame by `msg_id` (used when a copy of the same announcement is now on screen). */
    @Synchronized
    fun remove(msgId: Bytes8): Boolean = entries.remove(msgId) != null

    /**
     * Drops every frame that has outlived [maxAgeSec] or its own `expires_at`.
     *
     * This is the age half of the bound: a stale wait is *refused*, never resurrected, so the announcement feed
     * cannot grow a tail of frames that would only ever be dropped again.
     *
     * @return the frames removed, oldest first.
     */
    @Synchronized
    fun prune(nowSec: Long = clockSec()): List<Held> = pruneLocked(nowSec)

    @Synchronized
    fun clear() {
        entries.clear()
    }

    private fun pruneLocked(nowSec: Long): List<Held> {
        if (entries.isEmpty()) return emptyList()
        val stale = ArrayList<Held>()
        val it = entries.values.iterator()
        while (it.hasNext()) {
            val held = it.next()
            if (held.isStale(nowSec, maxAgeSec)) {
                stale.add(held)
                it.remove()
            }
        }
        return stale
    }

    companion object {
        /**
         * Hard cap on held announcements.
         *
         * Deliberately far below the §6.2 outbound queue cap (256): a held frame is pure RAM and pure nothing
         * (invisible until it verifies), while the outbound queue is work the phone owes peers. 32 distinct
         * unverifiable announcements is already a misconfigured or hostile neighbourhood.
         */
        const val DEFAULT_CAP: Int = 32

        /**
         * How long one frame may wait for its organizer key, in seconds.
         *
         * The same 300 s as the shared clock-skew tolerance ([BleSpec.CLOCK_SKEW_SEC]): a phone that lacks the
         * key for longer than the window the spec already tolerates between two clocks has effectively missed
         * the announcement, and the desk re-serves it over `GET /device/v1/announcements` anyway.
         */
        const val DEFAULT_MAX_AGE_SEC: Long = BleSpec.CLOCK_SKEW_SEC

        /**
         * The single placement rule for an unverified frame: hold it only when the *only* thing missing is the
         * organizer key.
         *
         * A bad signature, a wrong `src_id`, an expired frame or a non-broadcast destination are verdicts, not
         * waits, and are never held — so nothing on this list can be "displayed later" by any other route.
         */
        fun shouldHold(reason: DropReason, frame: LinkUpFrame): Boolean =
            reason == DropReason.UNKNOWN_KEY && isAnnouncementFrame(frame)

        /**
         * ALERT and STAGE_UPDATE are the two supervisor announcement kinds (SPEC §5.3); everything else keeps
         * its existing, final refusal.
         *
         * `key_id 0` is excluded because it is the self-signed marker ([ReportConstants.SELF_SIGNED_KEY_ID]):
         * §7.1 says an announcement can never be signed by it, so no key can ever fix that frame and holding it
         * would only consume the cap. It stays the final `unknown_key` drop it always was.
         *
         * HEATMAP is deliberately **not** held: it is a moving snapshot with a 60 s applicability window (HEAT.md
         * §5.5) and its own HTTP pull ([LinkUpBleService.acceptHeatmapFromSync]), so a stale held copy would be
         * worthless even if a key later appeared, and waiting would only delay the next real snapshot.
         *
         * REPORT / VOTE / RESOLVE never reach this check: they are self-signed (§7.1, `key_id 0`) and never
         * depend on the organizer key table.
         */
        fun isAnnouncementFrame(frame: LinkUpFrame): Boolean {
            if (frame.type != FrameType.BCAST) return false
            if (frame.bcastKind != BcastKind.ALERT && frame.bcastKind != BcastKind.STAGE_UPDATE) return false
            val keyId = frame.bcastKeyId ?: return false
            return keyId != ReportConstants.SELF_SIGNED_KEY_ID
        }
    }
}
