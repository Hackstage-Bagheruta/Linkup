package org.linkup.app.protocol

/**
 * ORG-ANDROID (task `4971d189`, review F1): the **single gate** in front of every cloud call of the
 * organizer sync.
 *
 * `shareIssueReportsOnline` is OFF on a fresh install, and until the user turns it on in Settings
 * **nothing** may reach the network: no enroll, no frame upload, no `reports/active` poll, no
 * announcement poll. This class is that decision, in one place, expressed as data so it can be
 * tested without an Android service:
 *
 * ```
 * run  <=>  configured && optedIn && foreground && online && transportRunning && !busy && dispatched
 * ```
 *
 * Two properties matter and both are pinned by [OrgSyncOptInTest]:
 *
 * 1. **Fail closed** — a missing coordinator, a false flag, background, offline or a busy worker all
 *    mean "no call", never "call anyway". The skip reason is kept for the debug line instead of
 *    being swallowed.
 * 2. **No queue growth while opted out** — [offer] refuses to enqueue a frame, so switching the
 *    feature off cannot leave a backlog that would be uploaded the moment it is switched back on.
 *
 * The scheduler never touches BLE and never blocks: [dispatch] is expected to hand the work to a
 * single worker thread, and the caller's tick thread only reads flags.
 */
class OrgSyncScheduler(
    private val coordinator: OrgCloudCoordinator?,
    private val optedIn: () -> Boolean,
    private val foreground: () -> Boolean,
    private val online: () -> Boolean,
    private val transportRunning: () -> Boolean = { true },
    /** Returns false when the worker rejected the task (executor shut down). */
    private val dispatch: (() -> Unit) -> Boolean = { job ->
        job()
        true
    },
    private val onSkip: (Skip) -> Unit = {},
) {
    enum class Skip {
        /** No usable HTTPS origin in this build, so there is nothing to gate. */
        NOT_CONFIGURED,

        /** `shareIssueReportsOnline` is OFF (the shipping default): the hard stop. */
        OPTED_OUT,

        /** NET policy: no cloud traffic in the background, same as HEAT and NET-LOC. */
        BACKGROUND,
        OFFLINE,

        /** The BLE service is stopped, so nothing of ours is running anyway. */
        TRANSPORT_STOPPED,

        /** A previous tick is still on the worker thread. */
        BUSY,

        /** The worker rejected the task (executor shut down mid-tick). */
        DISPATCH_REJECTED,
    }

    @Volatile
    var lastSkip: Skip? = null
        private set

    /** Ticks that actually ran the coordinator (i.e. produced network calls). */
    @Volatile
    var tickCount: Int = 0
        private set

    /** Ticks refused because the user has not opted in — the number that must stay put while OFF. */
    @Volatile
    var optedOutSkips: Int = 0
        private set

    /** Frames refused while opted out (never queued, never uploaded). */
    @Volatile
    var refusedOffers: Int = 0
        private set

    private val busy = java.util.concurrent.atomic.AtomicBoolean(false)

    fun isOptedIn(): Boolean = optedIn()

    /**
     * Queues one signed BCAST frame for upload — only when the user opted in. Returns the frame's
     * `msg_id` when it was queued, null when it was refused (opted out, not configured, not a
     * report frame).
     */
    fun offer(frame: ByteArray, nowSec: Long = System.currentTimeMillis() / 1000L): String? {
        val cloud = coordinator
        if (cloud == null) {
            lastSkip = Skip.NOT_CONFIGURED
            onSkip(Skip.NOT_CONFIGURED)
            return null
        }
        if (!optedIn()) {
            refusedOffers += 1
            lastSkip = Skip.OPTED_OUT
            onSkip(Skip.OPTED_OUT)
            return null
        }
        return cloud.offerFrame(frame, nowSec)
    }

    /** One tick. Returns true only when the coordinator actually ran. */
    fun tick(): Boolean {
        val cloud = coordinator ?: return skip(Skip.NOT_CONFIGURED)
        if (!optedIn()) return skip(Skip.OPTED_OUT)
        if (!transportRunning()) return skip(Skip.TRANSPORT_STOPPED)
        if (!foreground()) return skip(Skip.BACKGROUND)
        if (!online()) return skip(Skip.OFFLINE)
        if (!busy.compareAndSet(false, true)) return skip(Skip.BUSY)
        val accepted = try {
            dispatch {
                try {
                    cloud.tick()
                    tickCount += 1
                } catch (_: Exception) {
                    // A dead network must never disturb the BLE path.
                } finally {
                    busy.set(false)
                }
            }
        } catch (_: Exception) {
            busy.set(false)
            false
        }
        if (!accepted) {
            busy.set(false)
            return skip(Skip.DISPATCH_REJECTED)
        }
        lastSkip = null
        return true
    }

    /** Pending uploads (0 while opted out on a fresh install). */
    val pendingUploads: Int get() = coordinator?.pendingUploads ?: 0

    private fun skip(reason: Skip): Boolean {
        lastSkip = reason
        if (reason == Skip.OPTED_OUT) optedOutSkips += 1
        onSkip(reason)
        return false
    }
}
