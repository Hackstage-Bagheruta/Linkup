package org.linkup.app.ble

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.ForegroundServiceStartNotAllowedException
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.util.Log
import org.linkup.app.BluetoothStateReceiverCompat
import org.linkup.app.BuildConfig
import org.linkup.app.MainActivity
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FileSeenSetStore
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.FriendAckOutcome
import org.linkup.app.protocol.FriendQrDecision
import org.linkup.app.protocol.FriendConfirmOutcome
import org.linkup.app.protocol.FriendReqOutcome
import org.linkup.app.protocol.HeatmapSyncSettings
import org.linkup.app.protocol.HeatmapProtocol
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.LocFuse
import org.linkup.app.protocol.LocationSharingEngine
import org.linkup.app.protocol.Radar6ContradictionTracker
import org.linkup.app.protocol.RssiEst
import org.linkup.app.protocol.RssiEstSampleLog
import org.linkup.app.protocol.NetLocProtocol
import org.linkup.app.protocol.FileOrgKeyPersistence
import org.linkup.app.protocol.OrgKeyFingerprint
import org.linkup.app.protocol.OrgKeyImportEvent
import org.linkup.app.protocol.OrgKeyImportPrompt
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.OrganizerKeyImportCoordinator
import org.linkup.app.protocol.PairingAckPolicy
import org.linkup.app.protocol.PairingEngine
import org.linkup.app.protocol.PairingScanDecision
import org.linkup.app.protocol.Radar3
import org.linkup.app.protocol.PairingPromptState
import org.linkup.app.protocol.PairingReplayStore
import org.linkup.app.protocol.Radar6
import org.linkup.app.protocol.Radar6FindController
import org.linkup.app.protocol.Radar6FixHistory
import org.linkup.app.protocol.Radar6Plot
import org.linkup.app.protocol.Radar6TurnCapture
import org.linkup.app.protocol.QrParseResult
import org.linkup.app.protocol.QrPayload
import org.linkup.app.protocol.QrPayloadCodec
import org.linkup.app.protocol.QrScanPolicy
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.ResponderConfirmOutcome
import org.linkup.app.protocol.RelayPolicy
import org.linkup.app.protocol.RelayStats
import org.linkup.app.protocol.RelayTransportCounters
import org.linkup.app.protocol.ReportCategory
import org.linkup.app.protocol.ReportProtocol
import org.linkup.app.protocol.ReportSnapshot
import org.linkup.app.protocol.ReportStore
import org.linkup.app.protocol.ReportSyncService
import org.linkup.app.deviceapi.AnnouncementsSyncSettings
import org.linkup.app.deviceapi.DeviceApiClient
import org.linkup.app.deviceapi.OrgKeyFetchOutcome
import org.linkup.app.deviceapi.OrgKeysFetcher
import org.linkup.app.deviceapi.DirPendingFrameStore
import org.linkup.app.deviceapi.ReportSyncCoordinator
import org.linkup.app.deviceapi.ReportSyncQueue
import org.linkup.app.deviceapi.ReportSyncSettings
import org.linkup.app.protocol.SeenPersistDeadline
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.signal.CrowdLevelConstants
import org.linkup.app.signal.CrowdLevelHysteresis
import org.linkup.app.signal.CrowdLevelModel
import org.linkup.app.signal.FusedCrowdLevel
import org.linkup.app.signal.PassiveAdvertBatcher
import org.linkup.app.signal.PeopleEstimate
import org.linkup.app.signal.StageCrowdAggregator
import org.linkup.app.signal.StageGeofence
import org.linkup.app.signal.TotalCrowdEstimate
import org.linkup.app.signal.WindowedHll
import org.linkup.app.ui.ReleaseWording
import org.linkup.app.uplink.HttpUplinkService
import org.linkup.app.uplink.UplinkConfig
import org.linkup.app.uplink.UplinkOptIn
import org.linkup.app.widget.LinkUpAppWidgetProvider
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicInteger

/**
 * AUDIT-2 (e9d18722): outcome of importing a scanned LinkUp link.
 *
 * [orgKeyConfirmation] is set when an organizer key needs a user decision before it is added: the UI
 * shows that prompt and answers it with [LinkUpBleService.confirmOrgKeyImport] or
 * [LinkUpBleService.cancelOrgKeyImport]. Nothing is written to the organizer key table until then.
 */
data class QrImportOutcome(
    val message: String,
    val isError: Boolean,
    val orgKeyConfirmation: OrgKeyImportPrompt? = null,
)

data class DeliveredMessageItem(
    val msgId: Bytes8,
    val text: String,
    val hopTraceDisplay: String,
    val timestampMs: Long,
    val isOutgoing: Boolean,
    var deliveredTrace: String? = null,
    val peerUserId: Bytes8? = null,
    var deliveryStatus: MessageDeliveryStatus = if (deliveredTrace != null) {
        MessageDeliveryStatus.DELIVERED
    } else {
        MessageDeliveryStatus.SENDING
    },
    val ttlSec: Int = BleSpec.DEFAULT_MSG_TTL_SEC,
)

data class DeliveredBroadcastItem(
    val msgId: Bytes8,
    val kind: BcastKind,
    val body: String,
    val organizerLabel: String,
    val hopTraceDisplay: String,
    val timestampMs: Long,
)

interface LinkUpUiListener {
    fun onStateChanged()
}

/**
 * Foreground Service keeping Android BLE Peripheral + Central + 1-2 hop Relay alive
 * in Airplane Mode (Bluetooth ON, zero internet).
 */
class LinkUpBleService : Service(), Radar6FindBridge {
    inner class LocalBinder : Binder() {
        val service: LinkUpBleService get() = this@LinkUpBleService
    }

    private val binder = LocalBinder()
    private val mainHandler = Handler(Looper.getMainLooper())
    /**
     * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): the radio's own state broadcast. A radio that is off is a
     * state, not a failure, so turning Bluetooth back on is what restarts the scan — not a poll, and not an
     * invented scan failure. The decision of what a broadcast means lives in [BleAdapterEvents] (unit-tested);
     * this only registers and dispatches.
     */
    private val adapterStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(receiverContext: Context?, intent: Intent?) {
            val action = intent?.action
            val state = intent?.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
                ?: BluetoothAdapter.ERROR
            if (BleAdapterEvents.isAdapterOff(action, state)) {
                gattClient?.onAdapterTurnedOff()
            } else if (BleAdapterEvents.isAdapterOn(action, state)) {
                gattClient?.onAdapterTurnedOn()
            }
        }
    }
    private var adapterStateReceiverRegistered = false

    /**
     * BUGHUNT-2 (BH2-07): dedicated thread for the deferred seen-set write. It is deliberately not
     * [mainHandler] (file I/O) and not the BLE handler thread (the engine monitor is shared with it, and a
     * write queued behind it would still stall delivery).
     */
    private val seenPersistThread = HandlerThread("LinkUpSeenPersist").apply { start() }
    private val seenPersistHandler = Handler(seenPersistThread.looper)

    /** Idempotent: called from onCreate, and safe if the service is re-created after a process restart. */
    private fun registerAdapterStateReceiver() {
        if (adapterStateReceiverRegistered) return
        try {
            BluetoothStateReceiverCompat.register(this, adapterStateReceiver)
            adapterStateReceiverRegistered = true
        } catch (e: Exception) {
            appendLog("Bluetooth state receiver not registered: ${e.message}")
        }
    }
    private val workerExecutor = Executors.newSingleThreadExecutor()
    private val listeners = CopyOnWriteArrayList<LinkUpUiListener>()
    private val alertNotificationId = AtomicInteger(2000)
    /** BUGHUNT-2 (BH2-05): one pending render at a time, however many threads call [notifyUi]. */
    private val uiNotify = UiNotifyCoalescer()

    lateinit var identityStore: LocalIdentityStore
        private set
    lateinit var reportKeyStore: AnonymousReportKeyStore
        private set
    val reportStore = ReportStore()
    /** Optional online sync adapter (LOW-6 §6); ships OFF by default until hosting is chosen. */
    var reportSyncService: ReportSyncService? = null
    /**
     * DEVICE-API (LOW-6 §6): the real `/device/v1` transport. Bound in `onCreate` only in a build whose
     * [UplinkConfig] origin is a usable HTTPS base URL, and inert until the user turns on
     * "Share my reports with organizers" (default OFF). Every call runs on [workerExecutor], so the BLE
     * threads never wait for a socket and a captured report is never dropped while offline.
     */
    var reportSync: ReportSyncCoordinator? = null
        private set

    /**
     * ANNOUNCE-KEY-FETCH: pulls `GET /org/v1/keys` from the desk origin. Inert unless the build has a
     * usable HTTPS origin; created with the same gate as the DEVICE-API client, and refreshed on the
     * same pull pass, before the announcement feed, so a first-run phone can verify what it pulls.
     */
    var orgKeysFetcher: OrgKeysFetcher? = null
        private set

    private val reportSyncRunning = java.util.concurrent.atomic.AtomicBoolean(false)
    private var lastReportPullAtSec = 0L
    /**
     * UPLINK-ANDROID: HEAT-3 adapter bound to the build's cloud backend ([UplinkConfig]). Wired in
     * `onCreate` only when the build carries a usable HTTPS origin; uploads still require the user's
     * "Share crowd data" opt-in (default OFF) and only ever run in the foreground.
     */
    var heatmapSyncService: org.linkup.app.protocol.HeatmapSyncService? = null
        set(value) {
            field = value
            heatmapSyncCoordinator = org.linkup.app.protocol.HeatmapSyncCoordinator(value)
        }
    private var heatmapSyncCoordinator = org.linkup.app.protocol.HeatmapSyncCoordinator(null)
    private val heatmapSyncRunning = java.util.concurrent.atomic.AtomicBoolean(false)
    lateinit var ownUserId: Bytes8
        private set
    lateinit var orgKeyStore: OrgKeyStore
        private set
    /** AUDIT-2: confirm-before-import + persistence for QR-scanned organizer keys. */
    lateinit var orgKeyImport: OrganizerKeyImportCoordinator
        private set
    lateinit var peerRegistry: PeerSessionRegistry
        private set
    lateinit var relayEngine: RelayEngine
        private set
    lateinit var pairingEngine: PairingEngine
        private set
    /** RADAR-3: LOC (0x04) crypto, per-key seq, RAM-only received fixes. */
    lateinit var locSharing: LocationSharingEngine
        private set
    /**
     * NET-LOC: internet blind-mailbox client. The host is the build's cloud origin
     * (`BuildConfig.UPLINK_BASE_URL` via [UplinkConfig]); the transport is OFF until the user opts in
     * (default OFF), so BLE-only operation never opens a socket.
     */
    @Volatile
    var netLocClient: NetLocClient = NetLocClient.forBuild(enabledByUser = false)
        private set
    lateinit var stageWidgetStore: StageWidgetStore
        private set
    lateinit var logV1: LogV1Logger
        private set

    /**
     * PAIR-ACK (`513d0bd2`): urgent delivery windows for one-shot pairing frames (`FRIEND_ACK`, then the
     * RECEIPT). Shared with LinkUpGattClient, which relaxes the unknown-peer backoff and the identity
     * throttle while a window is open. Local policy only: no wire change.
     */
    private val pairingAckPolicy = PairingAckPolicy(nowMs = { SystemClock.elapsedRealtime() })

    @Volatile
    var activeStageName: String = "Main Stage"
        private set

    // CAL-3: close-ring crowd levels, geofenced stage attribution, and off-callback advert batching.
    private val advertBatcher = PassiveAdvertBatcher()
    private val closeRingCrowd = WindowedHll()
    private val crowdLevelHysteresis = CrowdLevelHysteresis()
    private var stageGeofence: StageGeofence? = null
    @Volatile
    private var lastLocation: Location? = null
    @Volatile
    private var localCrowdLevel: Int? = null
    @Volatile
    private var crowdStageName: String? = null
    @Volatile
    private var lastWidgetReloadMs: Long = 0L
    /** AUDIT-4 (5cc265ec): single shared LocationManager source for Radar + FestivalMapView. */
    lateinit var sharedLocation: SharedLocationController
        private set

    // RADAR-6 Phase 2: RAM-only r6 smoothing history + Find state machine. See Radar6FindBridge.
    private val radar6History = Radar6FixHistory()
    private val radar6Find = Radar6FindController()
    /** LOC-RSSI-EST C2 body-turn buffer (RAM only, ~20 s window). */
    private val radar6Turn = Radar6TurnCapture()
    private var turnPeer: Bytes8? = null
    @Volatile
    private var findPeer: Bytes8? = null
    private var findGpsMode = false
    private var findGpsListener: LocationListener? = null
    private var findLastRssi: Double? = null
    private var findWarmerColder: Radar6FindController.WarmerColder = Radar6FindController.WarmerColder.NONE
    private var r6LastPointIds: Set<String> = emptySet()
    private var r6LastListIds: Set<String> = emptySet()
    private var r6PointCount = 0
    private var r6ListCount = 0

    // LOC-RSSI-EST method C inputs (RAM only): per-peer RSSI + the finder's own GPS track.
    private val rssiEstLog = RssiEstSampleLog()
    private val rssiEstLock = Any()
    private val rssiEstWalkCache = HashMap<String, WalkCache>()

    /** Last NET receive time copied into the r6 history, so a 1 Hz render cannot duplicate it. */
    private val netHistoryRxAt = HashMap<String, Long>()

    /** Last method-C walk estimate per peer; recomputed at most 1 Hz and reused for its 10 s TTL. */
    private data class WalkCache(val computedAtSec: Long, val estimate: RssiEst.WalkEstimate?)

    private val crowdRefreshRunnable = object : Runnable {
        override fun run() {
            if (!isTransportRunning) return
            refreshCrowdWindow()
            scheduleHeatmapSync()
            scheduleDeviceSync()
            mainHandler.postDelayed(this, CROWD_REFRESH_MS)
        }
    }

    private val relayStatsRunnable = object : Runnable {
        override fun run() {
            if (!isTransportRunning) return
            emitRelayStatsSnapshot()
            mainHandler.postDelayed(this, RELAY_STATS_INTERVAL_MS)
        }
    }

    @Volatile
    private var lastAmbientRefreshMs: Long = 0L

    @Volatile
    private var currentRxPeerId: Bytes8? = null

    /** RADAR-3 §4: the radar tab is open (5 s cadence + FLAG_REQ). */
    @Volatile
    private var radarOpen: Boolean = false

    /** RADAR-3 §4 rule 5: per-friend last LOC transmission (and last coordinate frame). */
    private val locLastTxAtSec = HashMap<Bytes8, Long>()
    /**
     * RADAR-6 §Find: local receive time of each friend's last FLAG_REQ (2 s answer floor).
     *
     * BUGHUNT-2 (BH2-01): written from the BLE worker thread (`handleIncomingLoc`) and pruned on the
     * main thread by the 1 s tick. As a plain `HashMap` that interleaving was a
     * `ConcurrentModificationException` **on the main thread** — a process kill while a friend's LOC
     * happened to arrive during a tick.
     */
    private val lastReqAt = PeerRequestTimestamps()
    private val locLastCoordsTxAtSec = HashMap<Bytes8, Long>()
    private val netLastPutAtSec = java.util.concurrent.ConcurrentHashMap<Bytes8, Long>()
    private val netLastCoordsPutAtSec = java.util.concurrent.ConcurrentHashMap<Bytes8, Long>()
    private val netLastGetAtSec = java.util.concurrent.ConcurrentHashMap<Bytes8, Long>()
    private val netSyncRunning = java.util.concurrent.atomic.AtomicBoolean(false)

    private var gattServer: LinkUpGattServer? = null
    private var gattClient: LinkUpGattClient? = null

    @Volatile
    var isTransportRunning: Boolean = false
        private set

    @Volatile
    private var appInForeground: Boolean = false

    @Volatile
    private var userStoppedTransport: Boolean = false

    private val autoStartPollRunnable = object : Runnable {
        override fun run() {
            if (isTransportRunning || userStoppedTransport || listeners.isEmpty()) return
            if (BlePermissions.hasAllBlePermissions(this@LinkUpBleService)) {
                autoStartIfPermitted()
            } else {
                mainHandler.postDelayed(this, AUTO_START_POLL_MS)
            }
        }
    }

    private val expirySweepRunnable = object : Runnable {
        override fun run() {
            if (listeners.isEmpty()) return
            if (conversationStore.expireStaleOutgoing() > 0) {
                notifyUi()
            }
            mainHandler.postDelayed(this, EXPIRY_SWEEP_MS)
        }
    }

    private val pairingTickRunnable = object : Runnable {
        override fun run() {
            val nowMs = System.currentTimeMillis()
            val nowSec = nowMs / 1000L
            var changed = false
            if (listeners.isNotEmpty()) {
                pairingEngine.nextConfirmRetryIfDue(nowMs)?.let { retryFrame ->
                    relayEngine.enqueueDirectFrame(retryFrame)
                    gattClient?.nudgeKnownPeers()
                    changed = true
                }
                val timeouts = pairingEngine.tickTimeouts(nowSec)
                if (timeouts.isNotEmpty()) {
                    synchronized(messagesLock) {
                        pendingPairingNotice = timeouts.last().message to true
                    }
                    appendLog("Pairing timeout: ${timeouts.last().message}")
                    changed = true
                }
            }
            // RADAR-3 §4: per-friend LOC sender policy on the 1 s tick, with or WITHOUT a UI
            // listener, so proximity sharing keeps working while the screen is off (§3.1).
            runLocationSharingTick(nowSec)
            // NET-LOC §NET: foreground-only blind-mailbox PUT/GET (rate-limited inside NetLocProtocol).
            runNetLocationTick(nowSec)
            if (changed) notifyUi()
            mainHandler.postDelayed(this, PAIRING_TICK_MS)
        }
    }

    private val messagesLock = Any()
    private var pendingPairingNotice: Pair<String, Boolean>? = null
    private var conversationStore: ConversationHistoryStore = ConversationHistoryStore(null)
    /**
     * BUGHUNT-2 (BH2-06): bounded (was an unbounded `ArrayList`). Every verified ALERT — including
     * relayed ones from strangers — appends the full body text and nothing was ever dropped.
     */
    private val deliveredBroadcasts = BoundedAppendList<DeliveredBroadcastItem>(MAX_DELIVERED_BROADCASTS) { evicted ->
        readBroadcastIds.remove(evicted.msgId)
    }
    private var latestHeatmap: Pair<org.linkup.app.protocol.HeatmapSnapshot, Long>? = null

    /** HEAT-GRID v2: the newest verified cell snapshot (BLE v2 BCAST or GET /grid), RAM only. */
    private var latestHeatGrid: Pair<org.linkup.app.protocol.HeatGridSnapshot, Long>? = null

    private fun scheduleHeatmapSync() {
        // UPLINK-ANDROID privacy invariants: the HEAT path is opt-in (default OFF), foreground-only
        // (no background NET traffic) and skipped with no route, so a slow or dead network can never
        // stall the BLE transport — the sync runs on the worker executor and never on the BLE threads.
        if (!appInForeground || !isNetworkOnline()) return
        val sharing = UplinkOptIn.isCrowdSharingEnabled(this)
        if (!sharing) return
        if (heatmapSyncService == null || !heatmapSyncRunning.compareAndSet(false, true)) return
        val now = System.currentTimeMillis() / 1000L
        val loc = lastLocation
        val estimate = crowdPeopleEstimate()
        val level = localCrowdLevel
        // AUDIT-7: the asset is immutable, so HeatZonesAsset parses it once per process instead of on
        // every heatmap sync tick.
        val zones = org.linkup.app.map.HeatZonesAsset.polygons(this)
        val zone = if (loc != null && loc.hasAccuracy() && zones != null) {
            org.linkup.app.protocol.HeatZoneGeometry.attribute(zones, loc.longitude, loc.latitude, loc.accuracy.toDouble(), loc.time / 1000.0, now.toDouble())
        } else null
        val eligible = loc != null && level != null && estimate.available && zone != null &&
            org.linkup.app.protocol.HeatmapUplink.canUpload(sharing, estimate.activeForegroundSec, estimate.deviceCount,
                now - loc.time / 1000.0, if (loc.hasAccuracy()) loc.accuracy.toDouble() else 0.0, null, now)
        val uplink = if (eligible) runCatching {
            val people = estimate.peopleMid
            val bucket = when {
                people == null -> 255
                people < 25 -> 0
                people < 100 -> 1
                people < 300 -> 2
                people < 1000 -> 3
                else -> 4
            }
            val crowdSeed = org.linkup.app.protocol.CrowdKey.deriveCrowdSeed(reportKeyStore.getOrCreateSeed32())
            org.linkup.app.protocol.HeatmapUplink.sign(zone!!, level!!, bucket, now, crowdSeed)
        }.getOrNull() else null
        // HEAT-GRID v2 uplink: same level/bucket, but keyed by our own ~50 m cell at ANY venue (no Nibiru zone).
        val gridCell = if (loc != null && loc.hasAccuracy()) runCatching {
            org.linkup.app.protocol.HeatGrid.cellIdOf(
                Math.round(loc.latitude * 1_000_000.0),
                Math.round(loc.longitude * 1_000_000.0),
            )
        }.getOrNull() else null
        val gridEligible = loc != null && level != null && estimate.available && gridCell != null &&
            org.linkup.app.protocol.HeatGridUplink.canUpload(
                sharing,
                estimate.activeForegroundSec,
                estimate.deviceCount,
                now - loc.time / 1000.0,
                if (loc.hasAccuracy()) loc.accuracy.toDouble() else 0.0,
                null,
                now,
            )
        val gridUplink = if (gridEligible) runCatching {
            val people = estimate.peopleMid
            val gridBucket = when {
                people == null -> org.linkup.app.protocol.HeatGridUplink.UNKNOWN_BUCKET
                people < 25 -> 0
                people < 100 -> 1
                people < 300 -> 2
                people < 1000 -> 3
                else -> 4
            }
            val crowdSeed = org.linkup.app.protocol.CrowdKey.deriveCrowdSeed(reportKeyStore.getOrCreateSeed32())
            org.linkup.app.protocol.HeatGridUplink.sign(gridCell!!, level!!, gridBucket, now, crowdSeed)
        }.getOrNull() else null
        val accepted = workerExecutor.executeSafe {
            try {
                heatmapSyncCoordinator.run(now, sharing, uplink) { acceptHeatmapFromSync(it) }
                // HEAT-GRID v2 read: our own ~50 m cell. A server without HEAT_GRID=1 answers 404 and
                // nothing is stored (never a made-up cell).
                val ownCell = if (::sharedLocation.isInitialized) {
                    sharedLocation.lastLocation?.let { loc ->
                        runCatching {
                            org.linkup.app.protocol.HeatGrid.cellIdOf(
                                Math.round(loc.latitude * 1_000_000.0),
                                Math.round(loc.longitude * 1_000_000.0),
                            )
                        }.getOrNull()
                    }
                } else {
                    null
                }
                if (ownCell != null) {
                    heatmapSyncCoordinator.runGrid(now, ownCell) { acceptHeatmapFromSync(it) }
                }
                heatmapSyncCoordinator.runGridUplink(now, sharing, gridUplink)
            } finally {
                heatmapSyncRunning.set(false)
            }
        }
        if (!accepted) heatmapSyncRunning.set(false)
    }

    /** HEAT-GRID v2 snapshot for the map layer; null when none is fresh. Any venue, unlike v1 zones. */
    fun heatGridSnapshot(
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): org.linkup.app.protocol.HeatGridSnapshot? =
        synchronized(messagesLock) { latestHeatGrid?.takeIf { nowSec <= it.second }?.first }
    /**
     * DEVICE-API (LOW-6 §6): queue a REPORT/VOTE frame for `/device/v1/frames`.
     *
     * Called from the BLE path (its own report, its own vote, or a frame it carried), so it must stay
     * cheap: one small file write, no socket, and nothing the transport could wait on. Returns false
     * when sharing is off or the server would refuse the frame as not-this-install's
     * (`403 frame_not_owned`), which is the server's own identity rule rather than a client guess.
     */
    internal fun captureReportForSync(frame: LinkUpFrame): Boolean {
        val sync = reportSync ?: return false
        if (!ReportSyncSettings.isEnabled(this)) return false
        if (!sync.shouldPostRelayedFrame(frame, reportKeyStore.anonymousSrcIdHex())) return false
        return sync.capture(frame)
    }

    /**
     * ANNOUNCE-KEY-FETCH: one bounded refresh of the desk's public organizer key.
     *
     * Runs on [workerExecutor] inside [scheduleDeviceSync], so it inherits the existing gates (foreground
     * only, HTTPS origin present, and at least one of the two consents on). Four outcomes, and only one of them changes trust:
     * `Fetched` installs the new key set in the store's *fetched* slot; `Cached` does nothing (the key is
     * already trusted); `Failed` logs the word and leaves the table exactly as it was; `NotConfigured`
     * means this build has no HTTPS origin and no socket was opened.
     */
    private fun refreshOrgKeysOnce() {
        val fetcher = orgKeysFetcher ?: return
        when (val outcome = fetcher.refresh()) {
            is OrgKeyFetchOutcome.Fetched -> {
                val change = orgKeyStore.trustFetched(outcome.keys)
                appendLog(
                    "ORG-KEYS served=${outcome.served} skipped=${outcome.skipped} " +
                        "trusted=${outcome.keys.size} added=${change.added.map { it.keyId }} " +
                        "replaced=${change.replaced.map { it.keyId }} ttl=${outcome.ttlSec}s " +
                        "server_precedence=${outcome.precedence ?: "none"}"
                )
                if (change.changed) notifyUi()
            }
            is OrgKeyFetchOutcome.Failed ->
                // Never widens trust: the previous set (if any) is still the one that verifies.
                appendLog("ORG-KEYS fetch failed (${outcome.reason}); trust unchanged, kept=${outcome.keptKeys.size}")
            is OrgKeyFetchOutcome.Cached -> Unit
            OrgKeyFetchOutcome.NotConfigured -> Unit
        }
    }

    /**
     * DEVICE-API: one background pass - enroll if needed, drain due frames, and (at most once a minute)
     * pull the desk's exact report state and the organizer announcements.
     *
     * **Two consents, not one.** Receiving organizer announcements and sharing this phone's reports are
     * separate switches ([AnnouncementsSyncSettings] vs [ReportSyncSettings]), exactly as on iOS: until
     * ANNOUNCE-SYNC-ANDROID the announcement fetch was gated on "Share my reports with organizers", which
     * is OFF by default, so a fresh install never polled the feed and the Announcements screen could never
     * fill. The pass runs if *either* consent is on, and each half is gated on its own:
     *
     *  - organizer announcements: `GET /device/v1/announcements` (read-only, rows are signed frames);
     *  - reports: `POST /device/v1/frames` (drain) + `GET /device/v1/reports/active`.
     *
     * The org-key refresh is shared: both halves verify signed BCAST frames, and the key has to be in the
     * store *before* the rows that need it are judged.
     *
     * Same three gates as the HEAT path: foreground only, skipped with no route, and skipped in a build with
     * no HTTPS origin. Everything runs on [workerExecutor], so a dead network can never stall the BLE
     * transport.
     */
    private fun scheduleDeviceSync(force: Boolean = false) {
        if (!appInForeground || !isNetworkOnline()) return
        val reportsEnabled = ReportSyncSettings.isEnabled(this)
        val announcementsEnabled = AnnouncementsSyncSettings.isEnabled(this)
        if (!reportsEnabled && !announcementsEnabled) return
        val sync = reportSync ?: return
        val now = System.currentTimeMillis() / 1000L
        val due = reportsEnabled && sync.queue.hasDue(now)
        val pullDue = force || now - lastReportPullAtSec >= REPORT_PULL_INTERVAL_SEC
        if (!due && !pullDue) return
        if (!reportSyncRunning.compareAndSet(false, true)) return
        if (pullDue) lastReportPullAtSec = now
        val accepted = workerExecutor.executeSafe {
            try {
                // A fresh install has no `devices` row on the desk, so either feed would answer 401; enroll
                // once, before asking. Both clients re-enroll once on a 401 as well (`DeviceApiClient`).
                sync.enrollIfNeeded()
                if (due) {
                    val drained = sync.drain()
                    if (drained.attempted > 0) {
                        appendLog(
                            "DEVICE-API drain attempted=${drained.attempted} ok=${drained.accepted} " +
                                "rejected=${drained.rejected} retry=${drained.retryScheduled}" +
                                if (drained.stoppedUnauthorized) " unauthorized" else ""
                        )
                    }
                }
                if (pullDue) {
                    // ANNOUNCE-KEY-FETCH: refresh the desk's PUBLIC organizer key first, so the frames this
                    // same pass is about to pull have something to verify against. No key is ever installed
                    // from an unverified answer: the fetcher returns only a fully valid response, and even
                    // then it lands in the store's fetched slot, never in the bundled/imported table.
                    refreshOrgKeysOnce()
                    if (reportsEnabled) {
                        // since=0 on purpose: the desk feed is small (the server caps it at 200 rows) and a
                        // cursor is one more thing that can be wrong on a handset with a bad clock.
                        val applied = sync.pullActive(reportStore, orgKeyStore.publicKeysById(), 0L)
                        if (applied != null && applied > 0) {
                            appendLog("DEVICE-API feed applied=$applied")
                            notifyUi()
                        }
                    }
                    if (announcementsEnabled) {
                        pullAnnouncementsOnce(sync)
                    }
                }
            } catch (t: Throwable) {
                appendLog("DEVICE-API sync failed: ${t.javaClass.simpleName}")
            } finally {
                reportSyncRunning.set(false)
            }
        }
        if (!accepted) reportSyncRunning.set(false)
    }

    /**
     * ANNOUNCE-SYNC-ANDROID: one `GET /device/v1/announcements`, every row fed through the ordinary receive
     * path.
     *
     * Nothing here verifies anything itself: `handleIncomingFrame` decodes the frame, checks expiry/skew,
     * verifies it against the organizer key table, dedupes by `msg_id` — and parks it in
     * [org.linkup.app.protocol.PendingAnnouncementWaitlist] when the only defect is a `key_id` this phone
     * does not have yet, instead of dropping it. The desk's row `title`/`body` are never rendered (§5.3: the
     * authoritative value is inside the signed frame).
     *
     * `since=0` is deliberate (same reason as the active feed): the server caps its answer at 200 rows and
     * the shared `msg_id` dedup set makes a re-read free, while a cursor stored on a handset with a bad
     * clock can only lose announcements. iOS keeps a `server_time` cursor; that is a bandwidth saving, not
     * a correctness difference, and is listed as a known gap.
     */
    private fun pullAnnouncementsOnce(sync: ReportSyncCoordinator) {
        val frames = sync.pullAnnouncementFrames(0L)
        if (frames == null) {
            appendLog("DEVICE-API announcements unavailable this pass (feed unchanged)")
            return
        }
        // "Announced" is counted by msg_id, not by list length: `deliveredBroadcasts` is capped, so a size
        // comparison would go quiet exactly when the list is full.
        val before = synchronized(messagesLock) { getAnnouncementsSnapshot().map { it.msgId }.toSet() }
        for (raw in frames) {
            handleIncomingFrame(HTTP_ANNOUNCEMENT_SOURCE, raw)
        }
        val announced = synchronized(messagesLock) {
            getAnnouncementsSnapshot().count { it.msgId !in before }
        }
        if (frames.isNotEmpty()) {
            appendLog("DEVICE-API announcements rows=${frames.size} new=$announced")
            if (announced > 0) notifyUi()
        }
        // A key that just arrived can release announcements that were held (§ANNOUNCE-PENDING-KEYS); the
        // receive path already re-verifies on every frame, this only makes the log honest.
        if (relayEngine.pendingAnnouncementCount() > 0) {
            appendLog("ANNOUNCE pending=${relayEngine.pendingAnnouncementCount()} waiting for an organizer key")
        }
    }

    /** "Share my reports with organizers" - the same opt-in shape as the crowd uplink. */
    fun setReportSharingEnabled(enabled: Boolean) {
        UplinkOptIn.setReportSyncEnabled(this, enabled)
        if (enabled) scheduleDeviceSync(force = true)
    }

    fun isReportSharingEnabled(): Boolean = ReportSyncSettings.isEnabled(this)

    /** True when this build can offer the switch at all (a build with no HTTPS origin cannot). */
    fun isReportSharingOffered(): Boolean = ReportSyncSettings.isOffered

    /**
     * ANNOUNCE-SYNC-ANDROID: "Organizer announcements online" — ON by default, unlike every other cloud
     * switch, because it only governs *receiving* signed announcements (see [AnnouncementsSyncSettings]).
     * Separate from [isReportSharingEnabled] on purpose: reading the organizer's alerts does not share
     * anything this phone captured.
     */
    fun isAnnouncementsFetchEnabled(): Boolean = AnnouncementsSyncSettings.isEnabled(this)

    fun setAnnouncementsFetchEnabled(enabled: Boolean) {
        UplinkOptIn.setAnnouncementsFetchEnabled(this, enabled)
        // Turning it on should show the effect immediately rather than at the next 60 s tick.
        if (enabled) scheduleDeviceSync(force = true)
    }

    /** True when this build can offer the announcements switch at all. */
    fun isAnnouncementsFetchOffered(): Boolean = AnnouncementsSyncSettings.isOffered

    fun heatmapSnapshot(nowSec: Long = System.currentTimeMillis() / 1000L): org.linkup.app.protocol.HeatmapSnapshot? {
        val base = synchronized(messagesLock) { latestHeatmap?.takeIf { nowSec <= it.second }?.first }
        val levels = (base?.levels ?: List(32) { null }).toMutableList()
        var oldest = base?.timestamp
        val stages = relayEngine.stageUpdates()
        listOf("Main Stage", "Garden Stage").forEachIndexed { index, name ->
            val update = stages[name] ?: return@forEachIndexed
            val age = nowSec - update.createdAt
            val crowd = update.crowd ?: return@forEachIndexed
            if (age in -60 until 900 && index < levels.size) {
                levels[index] = crowd
                oldest = oldest?.let { minOf(it, update.createdAt) } ?: update.createdAt
            }
        }
        return oldest?.let { org.linkup.app.protocol.HeatmapSnapshot(it, levels) }
    }

    /** GET responses use the same validation, signature, expiry, dedup and relay path as BLE. */
    fun acceptHeatmapFromSync(raw: ByteArray): ReceiveOutcome {
        val decoded = FrameCodec.decode(raw)
        if (decoded !is org.linkup.app.protocol.FrameDecodeResult.Ok || decoded.frame.bcastKind != BcastKind.HEATMAP) {
            return ReceiveOutcome.Drop(org.linkup.app.protocol.DropReason.BROADCAST_KIND)
        }
        return relayEngine.onReceiveRaw(raw, locallyFetched = true)
    }
    private val readBroadcastIds = HashSet<Bytes8>()
    private var unlockedOrganizerSigningKey: Pair<Int, ByteArray>? = null
    @Volatile
    private var activeChatPeerId: Bytes8? = null
    private val transportLogs = ArrayDeque<String>()

    override fun onCreate() {
        super.onCreate()
        createNotificationChannels()
        // ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): registered as early as possible, because a radio that is
        // already off when the service starts is exactly the case this trigger exists for.
        registerAdapterStateReceiver()

        identityStore = LocalIdentityStore(this)
        reportKeyStore = AnonymousReportKeyStore(this)
        ownUserId = identityStore.getOrCreateUserId()
        orgKeyStore = loadPreloadedOrgKeys()
        // AUDIT-2 (e9d18722): restore QR-imported organizer keys so they survive a restart.
        orgKeyImport = OrganizerKeyImportCoordinator(
            store = orgKeyStore,
            persistence = FileOrgKeyPersistence(File(filesDir, "orgkeys/imported_v1.json")),
        ).also { it.restoreImported() }
        peerRegistry = PeerSessionRegistry(
            friendStore = PairedFriendStore(File(filesDir, "friends/paired_v1.dat")),
        )
        stageWidgetStore = StageWidgetStore(StageCrowdAggregator())
        logV1 = LogV1Logger(
            ownUserId = ownUserId,
            store = JsonlRingLogStore(LinkUpLogFileProvider.resolveLogFile(this)),
            enabled = BuildConfig.DEBUG,
        )
        loadWidgetSeed()
        loadStageGeofence()
        sharedLocation = SharedLocationController(this) { msg -> appendLog(msg) }.apply {
            addListener { loc ->
                this@LinkUpBleService.lastLocation = loc
                // RADAR-6 r6: own fixes feed the RAM-only smoothing history (10 s TTL at read).
                if (loc.hasAccuracy()) {
                    radar6History.add(
                        lat = loc.latitude,
                        lon = loc.longitude,
                        accuracyM = loc.accuracy.toDouble(),
                        atSec = loc.time / 1000L,
                    )
                    // LOC-RSSI-EST method C: the finder's own track pairs with RSSI samples.
                    synchronized(rssiEstLock) {
                        rssiEstLog.addOwnTrack(
                            lat = loc.latitude,
                            lon = loc.longitude,
                            accuracyM = loc.accuracy.toDouble(),
                            atSec = loc.time / 1000.0,
                        )
                    }
                }
                // r5 (#4682): a new own fix must move the radar dot even when no LOC arrives.
                if (radarOpen) notifyUi()
            }
        }

        // Load persisted §6.1 dedup seen set BEFORE BLE server/client start (task 7a8ff63f)
        val seenStore = FileSeenSetStore(File(filesDir, "relay/seen_dedup_v1.dat"))
        // Load persisted local message history (LOW-7 d33b313e; separate from dedup & friendships)
        conversationStore = ConversationHistoryStore(File(filesDir, "messages/history_v1.dat"))
        // Load persisted v1.3 §7.4 pairing replay cache & Ed25519/X25519 keys (LOW-2 5ddf4461)
        pairingEngine = PairingEngine(
            ownUserId = ownUserId,
            ownEd25519Seed32 = identityStore.getOrCreateEd25519Seed(),
            ownX25519Priv32 = identityStore.getOrCreateX25519PrivateKey(),
            replayStore = PairingReplayStore(File(filesDir, "pairing/replay_v1.dat")),
        )
        // RADAR-3 §5: per-key LOC seq persisted (coords never), received fixes RAM only.
        locSharing = LocationSharingEngine(
            ownId = ownUserId,
            ownX25519Priv32 = identityStore.getOrCreateX25519PrivateKey(),
            sequenceStore = SharedPrefsLocSequenceStore(
                getSharedPreferences(LOC_SHARING_PREFS_NAME, Context.MODE_PRIVATE),
            ),
        )

        // Load TE-1 local relay policy feature flags (both default OFF -> RelayPolicy.BASELINE)
        val te1Prefs = getSharedPreferences(RELAY_POLICY_PREFS_NAME, Context.MODE_PRIVATE)
        val relayPolicy = RelayPolicy.fromFlagLookup { key, defaultVal -> te1Prefs.getBoolean(key, defaultVal) }

        relayEngine = RelayEngine(
            ownUserId = ownUserId,
            orgKeyStore = orgKeyStore,
            seenPersistence = seenStore,
            // BUGHUNT-2 (BH2-07): a full seen-set rewrite per received frame, produced under the engine
            // monitor the BLE client also needs, is the one piece of disk I/O that can stall delivery.
            // Coalescing keeps it at most one rewrite per window; stop/destroy flushes the remainder.
            seenPersistMinIntervalSec = SEEN_PERSIST_MIN_INTERVAL_SEC,
            // BH2-07: the deferred write fires on the deadline itself, so a process kill that skips
            // onDestroy still costs at most one coalescing window.
            seenPersistDeadline = SeenPersistDeadline { delayMs, action ->
                seenPersistHandler.postDelayed(action, delayMs)
            },
            policy = relayPolicy,
            listener = object : RelayEventListener {
                override fun onMessageDelivered(frame: LinkUpFrame) {
                    val trace = FrameCodec.formatHopTrace(frame, ownUserId) { peerRegistry.resolveDisplayName(it) }
                    val text = frame.msgText ?: ""
                    conversationStore.addMessage(
                        DeliveredMessageItem(
                            msgId = frame.msgId,
                            text = text,
                            hopTraceDisplay = trace,
                            timestampMs = System.currentTimeMillis(),
                            isOutgoing = false,
                            peerUserId = frame.srcId,
                        )
                    )
                    appendLog("RX MSG DELIVERED msg=${frame.msgId.shortHex()} from=${frame.srcId.shortHex()} hop=${frame.hopCount}")
                    if (NotificationPolicy.shouldNotifyIncomingMessage(
                            senderId = frame.srcId,
                            ownUserId = ownUserId,
                            activeChatPeerId = activeChatPeerId,
                            isMuted = isNotificationsMuted(),
                            isDuplicate = false,
                            isPaired = peerRegistry.isPaired(frame.srcId),
                        )
                    ) {
                        postOfflineMessageNotification(frame.srcId, text)
                    }
                }

                override fun onReceiptDelivered(
                    receiptFrame: LinkUpFrame,
                    ackedMsgId: Bytes8,
                    queuePruned: Boolean,
                    rttMs: Long?,
                ) {
                    val paired = pairingEngine.onReceiveReceipt(receiptFrame)
                    if (paired != null) {
                        peerRegistry.pairFriend(
                            userId = paired.userId,
                            displayName = paired.displayName,
                            ed25519Pub = paired.ed25519Pub,
                            x25519Pub = paired.x25519Pub,
                        )
                        synchronized(messagesLock) {
                            pendingPairingNotice = "Paired with ${paired.displayName}" to false
                        }
                        appendLog("Mutual pairing finalized (A) (${paired.userId.shortHex()})")
                        notifyUi()
                        return
                    }
                    val trace = FrameCodec.formatHopTrace(receiptFrame, ownUserId) { peerRegistry.resolveDisplayName(it) }
                    conversationStore.markDelivered(ackedMsgId, trace)
                    val extra = if (rttMs != null) mapOf("rtt_ms" to rttMs) else emptyMap()
                    logV1.receiptRx(receiptFrame, ackedMsgId, queuePruned, currentRxPeerId, extra = extra)
                    appendLog("RX RECEIPT for msg=${ackedMsgId.shortHex()} (pruned=$queuePruned) via [$trace]")
                    notifyUi()
                }

                override fun onDirectControlFrameDelivered(frame: LinkUpFrame): DropReason? =
                    handleDirectControlFrame(frame)

                override fun onBroadcastVerifyResult(frame: LinkUpFrame, ok: Boolean, keyId: Int, reason: DropReason?) {
                    logV1.bcastVerify(frame, ok, keyId, currentRxPeerId, reason?.wireName)
                }

                override fun onAnnouncementHeld(frame: LinkUpFrame, keyId: Int, pendingCount: Int) {
                    // ANNOUNCE-PENDING-KEYS: not delivered and not displayed. The announcement stays invisible
                    // until a key for key_id exists, and is re-verified through this same receive path at that
                    // point. Nothing is added to deliveredBroadcasts and no notification is raised here.
                    appendLog(
                        "RX HELD msg=${frame.msgId.shortHex()} key_id=$keyId ($pendingCount waiting for a key)"
                    )
                }

                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
                    if (frame.bcastKind == BcastKind.HEATMAP) {
                        // PARITY-FIX-1 D4 / HEAT.md §5.5: apply only a snapshot that is not from the
                        // future by more than 60 s. It was already relayed/deduped by the pipeline
                        // (generic 300 s skew, same as iOS), so this is the store-level gate.
                        if (!HeatmapProtocol.isApplicable(frame.createdAt, System.currentTimeMillis() / 1000L)) {
                            appendLog("drop:future_timestamp HEATMAP")
                            return
                        }
                        val snapshot = org.linkup.app.protocol.HeatmapProtocol.decodePayload(frame.payload, frame.createdAt)
                        if (snapshot != null) {
                            synchronized(messagesLock) {
                                if (latestHeatmap == null || snapshot.timestamp > latestHeatmap!!.first.timestamp) {
                                    latestHeatmap = snapshot to frame.expiresAt
                                }
                            }
                            notifyUi()
                            return
                        }
                        // HEAT-GRID v2 payload (version byte 2): a cell grid for any venue. FrameCodec already
                        // accepted the payload and RelayEngine verified the organizer signature before this.
                        val grid = org.linkup.app.protocol.HeatGrid.decodeGridPayload(frame.payload)
                        if (grid is org.linkup.app.protocol.HeatGrid.DecodeResult.Ok) {
                            val gridSnapshot = org.linkup.app.protocol.HeatGridSnapshot(
                                timestamp = grid.snapshotAt,
                                expiresAt = frame.expiresAt,
                                cells = grid.cells,
                            )
                            synchronized(messagesLock) {
                                if (latestHeatGrid == null ||
                                    gridSnapshot.timestamp > latestHeatGrid!!.first.timestamp
                                ) {
                                    latestHeatGrid = gridSnapshot to frame.expiresAt
                                }
                            }
                            notifyUi()
                        }
                        return
                    }
                    val trace = FrameCodec.formatHopTrace(frame, ownUserId) { peerRegistry.resolveDisplayName(it) }
                    val kind = frame.bcastKind ?: return
                    val body = frame.bcastBodyText ?: ""
                    synchronized(messagesLock) {
                        deliveredBroadcasts.add(
                            DeliveredBroadcastItem(
                                msgId = frame.msgId,
                                kind = kind,
                                body = body,
                                organizerLabel = key.label,
                                hopTraceDisplay = trace,
                                timestampMs = System.currentTimeMillis(),
                            )
                        )
                    }
                    appendLog("RX VERIFIED BCAST (${key.label}) msg=${frame.msgId.shortHex()} hop=${frame.hopCount}")
                    if (stageUpdate != null) {
                        val applied = stageWidgetStore.applySignedStageUpdate(stageUpdate)
                        if (applied) {
                            persistAndRefreshWidget()
                        }
                    }
                    if (kind == BcastKind.ALERT &&
                        NotificationPolicy.shouldNotifyBroadcast(isMuted = isNotificationsMuted(), isDuplicate = false)
                    ) {
                        postOfflineOrganizerNotification(key.label, body, frame.hopCount)
                    }
                }

                override fun onReportFrameDelivered(frame: LinkUpFrame) {
                    val event = ReportProtocol.extractVerifiedEvent(frame) ?: return
                    val result = reportStore.apply(event)
                    appendLog("RX REPORT_EVENT ${event.kindName} msg=${frame.msgId.shortHex()} -> $result")
                    // DEVICE-API (§6): a REPORT/VOTE this phone carried is postable by it (the poster's
                    // own src_id is in the hop trace), so the desk sees reports from phones that were
                    // never online themselves. RESOLVE is organizer-signed and refused over HTTP.
                    captureReportForSync(frame)
                    notifyUi()
                }

                override fun onFrameQueued(frame: LinkUpFrame, isOriginated: Boolean) {
                    val tag = if (isOriginated) "ORIGINATED" else "RELAY_QUEUED"
                    appendLog("$tag ${frame.type} msg=${frame.msgId.shortHex()} hop=${frame.hopCount}/${frame.maxHops}")
                    gattClient?.nudgeKnownPeers()
                }
            },
        )

        val btManager = getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
        gattServer = LinkUpGattServer(
            context = this,
            bluetoothManager = btManager,
            identityBytesProvider = {
                IdentityCodec.encode(ownUserId, identityStore.getDisplayName())
            },
            workerExecutor = workerExecutor,
            onFrameReassembled = { fromAddress, frameBytes ->
                handleIncomingFrame(fromAddress, frameBytes)
            },
            onAdvStarted = { logV1.advStart() },
            onLog = { appendLog(it) },
        )

        gattClient = LinkUpGattClient(
            context = this,
            bluetoothManager = btManager,
            relayEngine = relayEngine,
            peerRegistry = peerRegistry,
            onPeerUpdated = { notifyUi() },
            onAmbientBleSeen = { address, rssi ->
                // CAL-3: O(1) locked per-device batching off main thread; drained on the 2 s crowd tick.
                advertBatcher.record(address, rssi, System.currentTimeMillis() / 1000L)
            },
            onFrameHandedOver = { frame ->
                if (frame.type == FrameType.MSG && conversationStore.markSent(frame.msgId)) {
                    notifyUi()
                }
            },
            logV1 = logV1,
            pairingAckPolicy = pairingAckPolicy,
            onLog = { appendLog(it) },
            relayPolicy = relayPolicy,
        )

        persistAndRefreshWidget()
        // UPLINK-ANDROID: bind both cloud transports to the one build-config origin. They stay inert
        // until the user opts in, and a build whose value is not a usable HTTPS origin binds nothing.
        netLocClient = NetLocClient.forBuild(UplinkOptIn.isNetLocationEnabled(this))
        heatmapSyncService = if (HeatmapSyncSettings.ENABLED) HttpUplinkService() else null
        // DEVICE-API (LOW-6 §6): the phone half of the organizer desk. Bound only when this build has a
        // usable HTTPS origin; the queue lives in app-private storage so a report captured offline
        // survives a process kill, and both directions still wait for the user's opt-in.
        if (ReportSyncSettings.isOffered) {
            val sync = ReportSyncCoordinator(
                queue = ReportSyncQueue(DirPendingFrameStore(File(filesDir, REPORT_SYNC_DIR))),
                client = DeviceApiClient(seedProvider = { reportKeyStore.getOrCreateSeed32() }),
            )
            reportSync = sync
            reportSyncService = sync.client
            orgKeysFetcher = OrgKeysFetcher()
            appendLog("DEVICE-API ready: ${sync.queue.size} frame(s) queued")
        }
        appendLog(ReleaseLogPolicy.formatServiceInitLog(ownUserId, identityStore.getDisplayName()))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundCompat()
        if (!isTransportRunning) {
            startBleTransport()
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder {
        scheduleAutoStartCheck()
        return binder
    }

    override fun onRebind(intent: Intent?) {
        super.onRebind(intent)
        scheduleAutoStartCheck()
    }

    override fun onDestroy() {
        // BH2-07: hand over the dedup state that the coalescing window may still be holding.
        if (::relayEngine.isInitialized) relayEngine.flushSeenPersistence()
        // BH2-07: the flush above is synchronous, so nothing is left to write; drop the armed deadline and
        // stop the thread it would have run on.
        seenPersistHandler.removeCallbacksAndMessages(null)
        seenPersistThread.quitSafely()
        mainHandler.removeCallbacks(autoStartPollRunnable)
        mainHandler.removeCallbacks(expirySweepRunnable)
        mainHandler.removeCallbacks(pairingTickRunnable)
        mainHandler.removeCallbacks(crowdRefreshRunnable)
        mainHandler.removeCallbacks(relayStatsRunnable)
        stopLocationUpdatesIfRegistered()
        stopBleTransport()
        gattClient?.shutdown()
        // ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): no receiver may outlive the service.
        if (adapterStateReceiverRegistered) {
            try {
                unregisterReceiver(adapterStateReceiver)
            } catch (_: IllegalArgumentException) {
            } finally {
                adapterStateReceiverRegistered = false
            }
        }
        workerExecutor.shutdownNow()
        super.onDestroy()
    }

    fun addListener(listener: LinkUpUiListener) {
        listeners.addIfAbsent(listener)
        scheduleAutoStartCheck()
        mainHandler.removeCallbacks(expirySweepRunnable)
        mainHandler.postDelayed(expirySweepRunnable, EXPIRY_SWEEP_MS)
        mainHandler.removeCallbacks(pairingTickRunnable)
        mainHandler.postDelayed(pairingTickRunnable, PAIRING_TICK_MS)
    }

    fun removeListener(listener: LinkUpUiListener) {
        listeners.remove(listener)
        if (listeners.isEmpty()) {
            mainHandler.removeCallbacks(autoStartPollRunnable)
            mainHandler.removeCallbacks(expirySweepRunnable)
            // RADAR-3 §3.1: keep the LOC proximity tick alive while transport + sharing are ON,
            // even with no bound UI (screen off / app in background).
            if (!(isTransportRunning && isLocationSharingEnabled())) {
                mainHandler.removeCallbacks(pairingTickRunnable)
            }
        }
    }

    private fun scheduleAutoStartCheck() {
        if (isTransportRunning || userStoppedTransport) return
        mainHandler.removeCallbacks(autoStartPollRunnable)
        mainHandler.post(autoStartPollRunnable)
    }

    private fun autoStartIfPermitted() {
        if (isTransportRunning || userStoppedTransport) return
        if (!BlePermissions.hasAllBlePermissions(this)) return
        try {
            startForegroundService(Intent(this, LinkUpBleService::class.java))
        } catch (e: Exception) {
            appendLog("autoStart startForegroundService deferred: ${e.message}")
        }
        if (!isTransportRunning) {
            startBleTransport()
        }
    }

    fun startBleTransport(): Boolean {
        userStoppedTransport = false
        mainHandler.removeCallbacks(autoStartPollRunnable)
        if (!BlePermissions.hasAllBlePermissions(this)) {
            appendLog("Cannot start BLE: missing runtime permissions")
            return false
        }
        startForegroundCompat()
        val srvOk = gattServer?.start() ?: false
        val cliOk = gattClient?.startScanning() ?: false
        isTransportRunning = srvOk || cliOk
        syncForegroundScanAccounting()
        if (isTransportRunning) {
            startPassiveLocationIfPermitted()
            mainHandler.removeCallbacks(crowdRefreshRunnable)
            mainHandler.postDelayed(crowdRefreshRunnable, CROWD_REFRESH_MS)
            mainHandler.removeCallbacks(relayStatsRunnable)
            mainHandler.postDelayed(relayStatsRunnable, RELAY_STATS_INTERVAL_MS)
            ensureTickScheduled()
        }
        appendLog("BLE transport start: srv=$srvOk cli=$cliOk running=$isTransportRunning")
        notifyUi()
        return isTransportRunning
    }

    fun stopBleTransport() {
        userStoppedTransport = true
        mainHandler.removeCallbacks(autoStartPollRunnable)
        gattClient?.stopScanning()
        gattServer?.stop()
        isTransportRunning = false
        mainHandler.removeCallbacks(crowdRefreshRunnable)
        mainHandler.removeCallbacks(relayStatsRunnable)
        mainHandler.removeCallbacks(pairingTickRunnable)
        // RADAR-6 Phase 2: end Find and drop the RAM-only smoothing history.
        radar6Find.exit()
        findPeer = null
        radar6Turn.clear()
        turnPeer = null
        findLastRssi = null
        findWarmerColder = Radar6FindController.WarmerColder.NONE
        setFindGpsMode(false)
        radar6History.clearAll()
        lastReqAt.clear()
        synchronized(rssiEstLock) {
            rssiEstLog.clear()
            rssiEstWalkCache.clear()
        }
        netHistoryRxAt.clear()
        r6LastPointIds = emptySet()
        r6LastListIds = emptySet()
        if (::sharedLocation.isInitialized) {
            sharedLocation.setSharingEnabled(false)
        }
        syncForegroundScanAccounting()
        // BH2-07: a user stop is a natural durability boundary for the dedup set.
        if (::relayEngine.isInitialized) relayEngine.flushSeenPersistence()
        appendLog("BLE transport stopped")
        notifyUi()
    }

    /** §8.1: Defaults to v=2 QR (&pk, &ik, &t); toggle legacyV1=true for v1.2 fallback. */
    fun ownPairQrUri(legacyV1: Boolean = false): String {
        val name = identityStore.getDisplayName()
        if (legacyV1) {
            return QrPayloadCodec.encodeFriendPair(ownUserId, name)
        }
        val token = pairingEngine.currentQrToken()
        return QrPayloadCodec.encodeFriendPairV2(
            userId = ownUserId,
            displayName = name,
            x25519Pub32 = pairingEngine.ownX25519Pub,
            ed25519Pub32 = pairingEngine.ownEd25519Pub,
            qrToken16 = token.token16,
        )
    }

    fun rotatePairQrToken() {
        pairingEngine.generateOrRotateQrToken()
        notifyUi()
    }

    fun activePairingPrompt(): PairingPromptState? = pairingEngine.activePrompt()

    fun consumePairingNotice(): Pair<String, Boolean>? = synchronized(messagesLock) {
        val n = pendingPairingNotice
        pendingPairingNotice = null
        n
    }

    fun confirmActivePairing() {
        val prompt = pairingEngine.activePrompt() ?: return
        when (prompt.role) {
            PairingPromptState.Role.INITIATOR_A -> {
                val confirmFrame = pairingEngine.onInitiatorUserConfirm()
                if (confirmFrame != null) {
                    relayEngine.enqueueDirectFrame(confirmFrame)
                    gattClient?.nudgeKnownPeers()
                    // QR-PAIR-FIX: one-shot like FRIEND_ACK/RECEIPT; the 60 s SAS window is all A has.
                    gattClient?.requestUrgentPairingDelivery(prompt.peerUserId)
                    appendLog("Sent FRIEND_CONFIRM -> ${prompt.peerUserId.shortHex()} (waiting for RECEIPT)")
                }
            }
            PairingPromptState.Role.RESPONDER_B -> {
                when (val res = pairingEngine.onResponderUserConfirm()) {
                    is ResponderConfirmOutcome.Completed -> {
                        peerRegistry.pairFriend(
                            userId = res.friend.userId,
                            displayName = res.friend.displayName,
                            ed25519Pub = res.friend.ed25519Pub,
                            x25519Pub = res.friend.x25519Pub,
                        )
                        relayEngine.enqueueDirectFrame(res.receiptFrame)
                        gattClient?.nudgeKnownPeers()
                        // PAIR-ACK: same one-shot RECEIPT situation, opened at the local confirm.
                        gattClient?.requestUrgentPairingDelivery(res.friend.userId)
                        synchronized(messagesLock) {
                            pendingPairingNotice = "Paired with ${res.friend.displayName}" to false
                        }
                        appendLog("Mutual pairing finalized (B) (${res.friend.userId.shortHex()})")
                    }
                    ResponderConfirmOutcome.WaitingForPeerConfirm -> {
                        appendLog("Confirmed SAS on B; waiting for FRIEND_CONFIRM from ${prompt.peerUserId.shortHex()}")
                    }
                    ResponderConfirmOutcome.NoActivePrompt -> Unit
                }
            }
        }
        notifyUi()
    }

    fun declineActivePairing() {
        val prompt = pairingEngine.activePrompt() ?: return
        when (prompt.role) {
            PairingPromptState.Role.INITIATOR_A -> {
                // QR-PAIR-FIX: a declined request must not still reach the peer later.
                pairingEngine.outboundReqMsgId(prompt.peerUserId)?.let { relayEngine.removeQueuedFrame(it) }
                pairingEngine.onInitiatorUserDecline()
            }
            PairingPromptState.Role.RESPONDER_B -> pairingEngine.onResponderUserDecline()
        }
        appendLog("Declined pairing with ${prompt.peerDisplayName}")
        notifyUi()
    }

    /**
     * PARITY-FIX-1 D6: verifies one direct-only frame and returns null only when it is accepted.
     * The RelayEngine inserts the msg_id into its dedup set on null, so a replayed FRIEND_* or LOC
     * cannot re-deliver; a rejected frame is never inserted.
     */
    private fun handleDirectControlFrame(frame: LinkUpFrame): DropReason? =
        when (frame.type) {
            FrameType.FRIEND_REQ -> {
                val existing = peerRegistry.friendKeysFor(frame.srcId)
                val ownReqBefore = pairingEngine.outboundReqMsgId(frame.srcId)
                when (val outcome = pairingEngine.onReceiveFriendReq(frame, existingFriendKeys = existing)) {
                    is FriendReqOutcome.PromptAndAck -> {
                        // QR-PAIR-FIX crossed scans: the engine answered the peer's request and retired ours, so
                        // our own FRIEND_REQ must not leave later and open a second prompt on the peer.
                        if (ownReqBefore != null && pairingEngine.outboundReqMsgId(frame.srcId) == null) {
                            relayEngine.removeQueuedFrame(ownReqBefore)
                            appendLog("Crossed scan: answering ${frame.srcId.shortHex()}'s request, own request withdrawn")
                        }
                        relayEngine.enqueueDirectFrame(outcome.ackFrame)
                        gattClient?.nudgeKnownPeers()
                        // PAIR-ACK (513d0bd2, iOS fe31fd99): at this instant we usually have never scanned
                        // the initiator, so nudgeKnownPeers() finds no identified peripheral and the ACK can
                        // sit in the outbox until its 30 s TTL. Open the urgent delivery window (relaxed
                        // unknown-peer gate + scan restart) and log the transport facts either way.
                        val ackDelivery = gattClient?.requestUrgentPairingDelivery(
                            peerUserId = frame.srcId,
                            ackMsgIdHex = outcome.ackFrame.msgId.toHex(),
                        )
                        if (ackDelivery != null) {
                            logV1.pairingAckQueued(
                                frame = outcome.ackFrame,
                                peerId = frame.srcId,
                                hasIdentifiedLink = ackDelivery.hasIdentifiedLink,
                                transportRunning = ackDelivery.isTransportRunning,
                                backgroundScan = ackDelivery.isBackgroundScanMode,
                                activeSessions = ackDelivery.activeSessions,
                                windowSec = BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC,
                            )
                        }
                        appendLog("RX valid FRIEND_REQ from ${outcome.prompt.peerDisplayName} (SAS=${outcome.prompt.sasCode})")
                        notifyUi()
                        null
                    }
                    is FriendReqOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_REQ from ${frame.srcId.shortHex()}")
                        outcome.reason
                    }
                }
            }
            FrameType.FRIEND_ACK -> {
                when (val outcome = pairingEngine.onReceiveFriendAck(frame)) {
                    is FriendAckOutcome.ShowSas -> {
                        appendLog("RX valid FRIEND_ACK from ${outcome.prompt.peerDisplayName} (SAS=${outcome.prompt.sasCode})")
                        notifyUi()
                        null
                    }
                    is FriendAckOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_ACK from ${frame.srcId.shortHex()}")
                        outcome.reason
                    }
                }
            }
            FrameType.FRIEND_CONFIRM -> {
                when (val outcome = pairingEngine.onReceiveFriendConfirm(frame)) {
                    is FriendConfirmOutcome.Completed -> {
                        peerRegistry.pairFriend(
                            userId = outcome.friend.userId,
                            displayName = outcome.friend.displayName,
                            ed25519Pub = outcome.friend.ed25519Pub,
                            x25519Pub = outcome.friend.x25519Pub,
                        )
                        relayEngine.enqueueDirectFrame(outcome.receiptFrame)
                        gattClient?.nudgeKnownPeers()
                        // PAIR-ACK: SPEC.md §7.4 / §7.4 keys A's friend record on this RECEIPT, so it gets
                        // the same urgent delivery window as the ACK (no pairing_ack_queued line: the
                        // window is opened for delivery, only FRIEND_ACK is tracked for tx_path).
                        gattClient?.requestUrgentPairingDelivery(frame.srcId)
                        synchronized(messagesLock) {
                            pendingPairingNotice = "Paired with ${outcome.friend.displayName}" to false
                        }
                        appendLog("Mutual pairing finalized (B) (${outcome.friend.userId.shortHex()})")
                        notifyUi()
                        null
                    }
                    is FriendConfirmOutcome.HeldPendingConfirm -> {
                        appendLog("Held FRIEND_CONFIRM in pending_confirm for ${frame.srcId.shortHex()}")
                        null
                    }
                    is FriendConfirmOutcome.AlreadyFinalized -> {
                        // Idempotent: iOS retries FRIEND_CONFIRM until it gets a RECEIPT.
                        // Re-send the exact original receipt bytes (same msg_id); never persist,
                        // notify or reset the sequence again.
                        relayEngine.enqueueDirectFrame(outcome.receiptFrame)
                        gattClient?.nudgeKnownPeers()
                        gattClient?.requestUrgentPairingDelivery(frame.srcId)
                        appendLog("Re-sent RECEIPT for duplicate FRIEND_CONFIRM from ${frame.srcId.shortHex()}")
                        null
                    }
                    is FriendConfirmOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_CONFIRM from ${frame.srcId.shortHex()}")
                        outcome.reason
                    }
                }
            }
            FrameType.LOC -> handleIncomingLoc(frame)
            else -> null
        }

    /** RADAR-3 §5: authenticate + decrypt one LOC from a paired friend (never logged, never stored). */
    private fun handleIncomingLoc(frame: LinkUpFrame): DropReason? {
        val peerXpk = peerRegistry.friendKeysFor(frame.srcId)?.x25519Pub
        if (peerXpk == null) {
            // §7: no ids/coordinates in LOC logs; still counted in loc_drop.
            locSharing.noteDrop()
            appendLog("drop:no_key LOC (unpaired sender)")
            return DropReason.UNKNOWN_KEY
        }
        val nowSec = System.currentTimeMillis() / 1000L
        return when (val outcome = locSharing.handleIncoming(frame, peerXpk, nowSec)) {
            is LocationSharingEngine.ReceiveOutcome.Accepted -> {
                // No coordinates or ids in logs (§7): only the flags.
                appendLog(
                    "RX LOC req=${outcome.plaintext.isRequest} nofix=${outcome.plaintext.isNoFix}",
                )
                // RADAR-6 r6: accepted coordinate fixes feed the RAM-only history for smoothing.
                val pt = outcome.plaintext
                if (pt.isRequest) {
                    // RADAR-6 §Find: remember when this friend last asked so the answer uses the
                    // 2 s floor (senderDecision lastReqAt); this is NOT a coordinate TX.
                    lastReqAt.note(frame.srcId, nowSec)
                }
                if (!pt.isNoFix && !pt.isStopRevoke && pt.accuracyDm > 0) {
                    radar6History.add(
                        peerId = frame.srcId.toHex(),
                        lat = pt.latE7 / 1e7,
                        lon = pt.lonE7 / 1e7,
                        accuracyM = pt.accuracyDm / 10.0,
                        atSec = nowSec,
                    )
                }
                notifyUi()
                null
            }
            is LocationSharingEngine.ReceiveOutcome.Dropped -> {
                appendLog("drop:${outcome.reason.wireName} LOC")
                outcome.reason
            }
        }
    }

    // --- RADAR-3 §4 sender + public radar API ---

    /** RADAR-3 §3.1: keep the 1 s tick alive while a UI is bound, or while sharing is ON in the background. */
    private fun ensureTickScheduled() {
        if (listeners.isEmpty() && !(isTransportRunning && isLocationSharingEnabled())) return
        mainHandler.removeCallbacks(pairingTickRunnable)
        mainHandler.postDelayed(pairingTickRunnable, PAIRING_TICK_MS)
    }

    /** Radar tab visible: 5 s cadence + FLAG_REQ; closing it falls back to the 30 s proximity cadence. */
    fun setRadarOpen(open: Boolean) {
        if (radarOpen == open) return
        radarOpen = open
        if (::sharedLocation.isInitialized) {
            sharedLocation.setRadarOpen(open)
        }
        if (open) {
            runLocationSharingTick(System.currentTimeMillis() / 1000L)
        }
    }

    /** AUDIT-4: FestivalMapView visible on screen; shares the service's single location source. */
    fun setMapOpen(open: Boolean) {
        if (::sharedLocation.isInitialized) {
            sharedLocation.setMapOpen(open)
        }
    }

    fun isLocationSharingEnabled(): Boolean =
        getSharedPreferences(LOC_SHARING_PREFS_NAME, MODE_PRIVATE)
            .getBoolean(KEY_SHARE_POSITION, false)

    fun wasLocationSharingPromptShown(): Boolean =
        getSharedPreferences(LOC_SHARING_PREFS_NAME, MODE_PRIVATE)
            .getBoolean(KEY_SHARE_POSITION_PROMPTED, false)

    fun markLocationSharingPromptShown() {
        getSharedPreferences(LOC_SHARING_PREFS_NAME, MODE_PRIVATE)
            .edit().putBoolean(KEY_SHARE_POSITION_PROMPTED, true).apply()
    }

    /**
     * Settings toggle "Share my position with friends nearby" (§3). Turning it OFF sends one
     * FLAG_STOP to each friend who got coordinates from us in the last 45 s.
     */
    fun setLocationSharingEnabled(enabled: Boolean) {
        val wasEnabled = isLocationSharingEnabled()
        getSharedPreferences(LOC_SHARING_PREFS_NAME, MODE_PRIVATE)
            .edit().putBoolean(KEY_SHARE_POSITION, enabled).apply()
        if (::sharedLocation.isInitialized) {
            sharedLocation.setSharingEnabled(enabled)
        }
        if (enabled) {
            // Take the location FGS type while this phone shares its position (background TX).
            startForegroundCompat()
            ensureTickScheduled()
            runLocationSharingTick(System.currentTimeMillis() / 1000L)
        } else if (wasEnabled) {
            sendLocationSharingStops()
            // Demote back to connectedDevice-only once sharing is OFF.
            startForegroundCompat()
            if (listeners.isEmpty()) mainHandler.removeCallbacks(pairingTickRunnable)
        }
        notifyUi()
    }

    fun locationSharingEntry(peerId: Bytes8): Radar3.ReceivedEntry? = locSharing.entry(peerId)

    fun netLocationFix(
        peerId: Bytes8,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): Radar3.NetFix? =
        netLocClient.currentFix(peerId, nowSec)?.let {
            Radar3.NetFix(
                lat = it.lat,
                lon = it.lon,
                accuracyM = it.accuracyM,
                createdAt = it.createdAt,
                rxAt = it.rxAt,
            )
        }

    fun setNetLocConfig(config: NetLocConfig) {
        netLocClient = NetLocClient(config)
    }

    /**
     * UPLINK-ANDROID: "Share crowd data" is a real opt-in now. ON => HEAT `POST /crowd` and
     * `GET /heatmap` against [UplinkConfig.baseUrl] while the app is in the foreground; OFF (the
     * default) => no crowd traffic at all, the local HLL/organizer heatmap keeps working.
     */
    fun setCrowdSharingEnabled(enabled: Boolean) {
        UplinkOptIn.setCrowdSharingEnabled(this, enabled)
        if (enabled) scheduleHeatmapSync()
    }

    fun isCrowdSharingEnabled(): Boolean = UplinkOptIn.isCrowdSharingEnabled(this)

    /**
     * UPLINK-ANDROID: "Friend location over internet" (RADAR-3 §NET). OFF by default: the blind
     * mailbox is the only path that tells a server this phone exists, so it needs an explicit yes.
     * RADAR-3 §NET.4 still applies on top (foreground only, BLE-first, sharing ON for coordinates).
     */
    fun setNetLocationEnabled(enabled: Boolean) {
        UplinkOptIn.setNetLocationEnabled(this, enabled)
        netLocClient = NetLocClient.forBuild(enabled)
        if (enabled) ensureTickScheduled()
    }

    fun isNetLocationEnabled(): Boolean = UplinkOptIn.isNetLocationEnabled(this)

    /** Latest own fix for the radar plot: (lat, lon, accuracyM, ageSec). */
    fun ownRadarFix(nowSec: Long = System.currentTimeMillis() / 1000L): Radar3.OwnFixWithCoords? {
        val loc = lastLocation ?: return null
        if (!loc.hasAccuracy()) return null
        return Radar3.OwnFixWithCoords(
            fix = Radar3.OwnFix(age = (nowSec - loc.time / 1000L).coerceAtLeast(0L), accuracyM = loc.accuracy.toDouble()),
            lat = loc.latitude,
            lon = loc.longitude,
        )
    }

    // --- RADAR-6 Phase 2: Radar6FindBridge (Find state is RAM only; nothing extra is persisted) ---

    /** Fused fix + its r6 plot + the methods that produced it (LOC-FUSE). */
    private data class FusedPlotState(
        val fused: LocFuse.Fused?,
        val plot: Radar6Plot,
        val sources: List<LocFuse.Source>,
        val methodKeys: List<String>,
        /** LOG-v1 `radar_plot`: the friend's RSSI only while it is fresh (≤ 10 s), else null. */
        val freshRssiDbm: Double? = null,
    )

    /** RADAR-PRECISION F1 hysteresis holder: one state per friend, stepped once per radar tick. */
    private val radar6Contradiction = Radar6ContradictionTracker()
    private val radar6ContradictionLock = Any()

    /**
     * F1 (§9): one hysteresis step per paired friend per radar tick, on the same GPS distance the
     * plot uses. The probe pass runs the instantaneous rule ([Radar6.rssiContradictsGps] via the
     * same fused plot) and does NOT write the `radar_plot` LOG line — the real pass does that once.
     * Mirrors iOS `AppState.radar6StepContradictions`.
     */
    private fun stepRadar6Contradictions(
        nowSec: Long,
        ownFix: Radar6.OwnFix?,
        ownHistory: List<Radar6.Fix>,
        paired: List<PeerSnapshot>,
    ) {
        val instant = HashMap<String, Boolean>(paired.size)
        for (snap in paired) {
            val peerIdHex = snap.userId.toHex()
            val probe = fusedPlotCore(
                peerId = snap.userId,
                peerIdHex = peerIdHex,
                nowSec = nowSec,
                ownFix = ownFix,
                ownHistory = ownHistory,
                rssiDistanceM = snap.distanceM,
                rssiContradicted = null,
            )
            instant[peerIdHex] = (probe.plot as? Radar6Plot.Point)?.rssiOverride == true
        }
        synchronized(radar6ContradictionLock) { radar6Contradiction.step(nowSec, instant) }
    }

    /**
     * RADAR-6 r6 radar for the Activity: every paired friend is either a point + halo (fresh GPS)
     * or a no-direction list entry. NET mailbox fixes are added to the history on read so the
     * same smoothing path serves BLE and NET (60 s at read time).
     */
    override fun radar6RadarData(nowSec: Long): Radar6RadarData {
        refreshRssiEstInputs()
        val own = ownRadarFix(nowSec)
        val ownFix = own?.let { Radar6.OwnFix(it.lat, it.lon, it.fix.accuracyM, it.fix.age) }
        val ownHistory = radar6History.ownHistory()
        val paired = peerRegistry.snapshots().filter { it.isPaired }
        // F1: the held contradiction state must be stepped BEFORE the plots are built, so the plot
        // reads this tick's state rather than a stale one.
        stepRadar6Contradictions(nowSec, ownFix, ownHistory, paired)
        val points = ArrayList<Radar6Point>()
        val list = ArrayList<Radar6ListEntry>()
        for (snap in paired) {
            val peerIdHex = snap.userId.toHex()
            val name = peerRegistry.resolveDisplayName(snap.userId) ?: snap.displayName
            val state = fusedPlotFor(
                peerId = snap.userId,
                peerIdHex = peerIdHex,
                nowSec = nowSec,
                ownFix = ownFix,
                ownHistory = ownHistory,
                rssiDistanceM = snap.distanceM,
            )
            when (val plot = state.plot) {
                is Radar6Plot.Point ->
                    points.add(plot.toRadar6Point(peerIdHex, name, sources = state.methodKeys))
                is Radar6Plot.ListEntry ->
                    list.add(plot.toRadar6ListEntry(peerIdHex, name, sources = state.methodKeys))
            }
        }
        val sortedPoints = points.sortedWith(compareBy({ it.clamped }, { it.distanceM }))
        val sortedList = list.sortedBy { it.name.lowercase() }
        // Counters move only when the visible set changes, not on every 1 s render.
        val pointIds = sortedPoints.map { it.peerIdHex }.toSet()
        val listIds = sortedList.map { it.peerIdHex }.toSet()
        if (pointIds != r6LastPointIds) {
            r6PointCount += pointIds.size
            r6LastPointIds = pointIds
        }
        if (listIds != r6LastListIds) {
            r6ListCount += listIds.size
            r6LastListIds = listIds
        }
        return Radar6RadarData(
            points = sortedPoints,
            nearbyNoDirection = sortedList,
            rangeM = Radar6.pickRangeM(sortedPoints.firstOrNull()?.distanceM),
        )
    }

    override fun radar6FindSnapshot(): Radar6FindSnapshot? {
        val peerId = findPeer ?: return null
        val nowSec = System.currentTimeMillis() / 1000L
        val peerIdHex = peerId.toHex()
        refreshRssiEstInputs()
        val name = peerRegistry.resolveDisplayName(peerId) ?: peerId.shortHex()
        val own = ownRadarFix(nowSec)
        val ownFix = own?.let { Radar6.OwnFix(it.lat, it.lon, it.fix.accuracyM, it.fix.age) }
        val peerSnapshot = peerRegistry.snapshots().firstOrNull { it.userId == peerId }
        val rssi = peerSnapshot?.distanceM
        // FIND-WARMTH trend input: the 1 s tick writes findLastRssi; before that (or when the
        // peer has not been seen this tick) fall back to the peer's own filtered RSSI.
        val findRssiDbm = findLastRssi ?: peerSnapshot?.filteredRssiDbm
        val state = fusedPlotFor(
            peerId = peerId,
            peerIdHex = peerIdHex,
            nowSec = nowSec,
            ownFix = ownFix,
            ownHistory = radar6History.ownHistory(),
            rssiDistanceM = rssi,
        )
        val fused = state.fused
        // Age of the newest method that actually contributed to the fused fix.
        val ageSec = if (fused == null) {
            null
        } else {
            state.sources.filter { it.source in fused.used }
                .maxOfOrNull { it.at }
                ?.let { (nowSec - it).coerceAtLeast(0.0).toLong() }
        }
        val imprecise = locFuseImprecise(fused)
        return when (val plot = state.plot) {
            is Radar6Plot.Point -> Radar6FindSnapshot(
                peerIdHex = peerIdHex,
                name = name,
                distanceM = plot.distanceM,
                trueDistanceM = plot.trueDistanceM,
                haloM = plot.haloM,
                label = plot.label,
                labelKind = plot.labelKind,
                ageSec = ageSec,
                accuracyM = plot.peer.accuracyM,
                warmerColder = findWarmerColder,
                sessionCount = radar6Find.sessionCount,
                rssiDbm = findRssiDbm,
                sources = state.methodKeys,
                imprecise = imprecise,
            )
            is Radar6Plot.ListEntry -> Radar6FindSnapshot(
                peerIdHex = peerIdHex,
                name = name,
                distanceM = plot.distanceM,
                trueDistanceM = null,
                haloM = null,
                label = plot.label,
                labelKind = null,
                ageSec = ageSec,
                accuracyM = null,
                warmerColder = findWarmerColder,
                sessionCount = radar6Find.sessionCount,
                rssiDbm = findRssiDbm,
                sources = state.methodKeys,
                imprecise = false,
            )
        }
    }

    /**
     * Feeds the latest per-peer filtered RSSI into the method-C log. [PeerSnapshot.lastSeenMs] is
     * the advert time, so repeated 1 s polls of the same advert are deduplicated in the log; the
     * sample keeps the advert timestamp, never the poll time.
     */
    private fun refreshRssiEstInputs() {
        val snaps = peerRegistry.snapshots()
        synchronized(rssiEstLock) {
            for (snap in snaps) {
                if (!snap.isPaired || snap.lastSeenMs <= 0L) continue
                rssiEstLog.addRssi(
                    peerIdHex = snap.userId.toHex(),
                    rssiDbm = snap.filteredRssiDbm,
                    atSec = snap.lastSeenMs / 1000.0,
                    seenAtMs = snap.lastSeenMs,
                )
            }
        }
    }

    /**
     * Method C, rate-limited: at most one grid posterior per second per peer. A computed estimate is
     * reused while it is inside its 10 s TTL ([LocFuse.TTL_RSSI_SEC]) if a later recompute has too
     * few fresh samples, but `at` is always the COMPUTATION time — a stale estimate can never
     * pretend to be fresh, and the fusion drops it when it is older than 10 s.
     */
    private fun walkEstimateSource(peerIdHex: String, nowSec: Long): LocFuse.Source? {
        synchronized(rssiEstLock) {
            val cached = rssiEstWalkCache[peerIdHex]
            if (cached != null && nowSec - cached.computedAtSec < 1L) {
                return cached.estimate?.let { RssiEst.toFuseSource(it, cached.computedAtSec.toDouble()) }
            }
            val samples = rssiEstLog.walkSamples(peerIdHex, nowSec.toDouble())
            // Method C is about a friend whose adverts are still arriving: never resurrect a peer
            // that has been out of range for more than the fusion TTL (10 s) with old samples.
            val newestSampleSec = samples.lastOrNull()?.atSec
            if (newestSampleSec == null || nowSec - newestSampleSec > LocFuse.TTL_RSSI_SEC) {
                rssiEstWalkCache[peerIdHex] = WalkCache(nowSec, null)
                return null
            }
            val fresh = RssiEst.estimateFromWalk(
                samples = samples,
                ownTrack = rssiEstLog.ownTrack(nowSec.toDouble()),
            )
            if (fresh != null) {
                rssiEstWalkCache[peerIdHex] = WalkCache(nowSec, fresh)
                return RssiEst.toFuseSource(fresh, nowSec.toDouble())
            }
            val keep = cached?.estimate
            if (cached != null && keep != null && nowSec - cached.computedAtSec <= LocFuse.TTL_RSSI_SEC) {
                return RssiEst.toFuseSource(keep, cached.computedAtSec.toDouble())
            }
            rssiEstWalkCache[peerIdHex] = WalkCache(nowSec, null)
            return null
        }
    }

    /** All methods available for one friend on the finder clock (BLE 45 s, NET 60 s, RSSI 10 s). */
    private fun locFuseSourcesFor(peerId: Bytes8, peerIdHex: String, nowSec: Long): List<LocFuse.Source> {
        val ble = Radar3.cachedFix(locSharing.entry(peerId), nowSec)?.let {
            LocFuse.Source(LocFuse.SOURCE_BLE, it.lat, it.lon, it.accuracyM, it.rxAt.toDouble())
        }
        val net = netLocationFix(peerId, nowSec)?.let { fix ->
            val rxAt = fix.rxAt ?: nowSec
            val historyKey = fix.rxAt ?: fix.createdAt
            // Keep the raw NET fix in the r6 smoothing history once per receive (same path as BLE).
            synchronized(rssiEstLock) {
                if (netHistoryRxAt[peerIdHex] != historyKey) {
                    radar6History.add(peerIdHex, fix.lat, fix.lon, fix.accuracyM, rxAt)
                    netHistoryRxAt[peerIdHex] = historyKey
                }
            }
            LocFuse.Source(LocFuse.SOURCE_NET, fix.lat, fix.lon, fix.accuracyM, rxAt.toDouble())
        }
        val rssi = walkEstimateSource(peerIdHex, nowSec)
        return collectLocFuseSources(ble, net, rssi)
    }

    /** LOC-FAR: last `radar_plot` detail + time per friend (RAM only). */
    private val radarPlotLogState = HashMap<String, Pair<Map<String, Any>, Long>>()

    /** LOG-v1 `radar_plot`: at most once per friend per 30 s unless the detail changes. Never coordinates. */
    private fun logRadarPlot(peerId: Bytes8, peerIdHex: String, detail: Map<String, Any>, nowSec: Long) {
        synchronized(radarPlotLogState) {
            val last = radarPlotLogState[peerIdHex]
            if (last != null && last.first == detail && nowSec - last.second < Radar6.LOG_MIN_INTERVAL_SEC) return
            radarPlotLogState[peerIdHex] = detail to nowSec
        }
        if (::logV1.isInitialized) logV1.radarPlot(peerId, detail)
    }

    /**
     * Fuse the friend's methods, then hand the fused fix to r6 (never a second "where" notion).
     *
     * F1: the plot reads the HELD hysteresis state for this friend, so a single rebound of the RSSI
     * cannot flip the distance back to a confidently-wrong indoor GPS on the next frame.
     */
    private fun fusedPlotFor(
        peerId: Bytes8,
        peerIdHex: String,
        nowSec: Long,
        ownFix: Radar6.OwnFix?,
        ownHistory: List<Radar6.Fix>,
        rssiDistanceM: Double?,
    ): FusedPlotState {
        val held = synchronized(radar6ContradictionLock) { radar6Contradiction.active(peerIdHex) }
        val state = fusedPlotCore(peerId, peerIdHex, nowSec, ownFix, ownHistory, rssiDistanceM, held)
        (state.plot as? Radar6Plot.Point)?.let { point ->
            logRadarPlot(peerId, peerIdHex, Radar6.logDetail(point, state.freshRssiDbm), nowSec)
        }
        return state
    }

    /** [fusedPlotFor] without the hold: [rssiContradicted] null = the instantaneous F1 rule (probe pass). */
    private fun fusedPlotCore(
        peerId: Bytes8,
        peerIdHex: String,
        nowSec: Long,
        ownFix: Radar6.OwnFix?,
        ownHistory: List<Radar6.Fix>,
        rssiDistanceM: Double?,
        rssiContradicted: Boolean?,
    ): FusedPlotState {
        val sources = locFuseSourcesFor(peerId, peerIdHex, nowSec)
        // LOC-FAR (6db53ab1, LOC-FUSE §8): the friend's fresh CAL-2 Kalman RSSI overrides a far indoor GPS distance.
        val snap = peerRegistry.snapshots().firstOrNull { it.userId == peerId }
        val rssiAgeSec = snap?.takeIf { it.lastSeenMs > 0L }?.let { (nowSec * 1000L - it.lastSeenMs) / 1000.0 }
        val rssiDbm = rssiAgeSec?.let { snap?.filteredRssiDbm }
        val result = LocFuse.plotR6Fused(
            now = nowSec,
            own = ownFix,
            sources = sources,
            ownHistory = ownHistory,
            peerHistory = radar6History.history(peerIdHex),
            rssiDistanceM = rssiDistanceM,
            rangeM = null,
            peerMaxAgeSec = Radar6.PEER_FIX_TTL_SEC,
            rssiDbm = rssiDbm,
            rssiAgeSec = rssiAgeSec,
            rssiContradicted = rssiContradicted,
        )
        return FusedPlotState(
            fused = result.fused,
            plot = result.plot,
            sources = sources,
            methodKeys = locFuseMethodKeys(result.fused, sources),
            freshRssiDbm = rssiDbm.takeIf { rssiAgeSec != null && rssiAgeSec in 0.0..Radar6.CLOSE_RSSI_MAX_AGE_SEC },
        )
    }

    fun hasBackgroundLocationPermission(): Boolean =
        checkSelfPermission(Manifest.permission.ACCESS_BACKGROUND_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * RADAR-3 §3.1 Android: the BLE foreground service keeps running in the background, so
     * proximity sending continues with ACCESS_FINE_LOCATION (BACKGROUND only if already granted,
     * never requested for this feature).
     */
    fun canShareLocationInBackground(): Boolean =
        hasBackgroundLocationPermission() ||
            checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    private fun sendLocationSharingStops() {
        val nowSec = System.currentTimeMillis() / 1000L
        val nowMs = System.currentTimeMillis()
        val friends = peerRegistry.snapshots()
            .filter { it.isPaired }
            .mapNotNull { snap ->
                val hasKey = peerRegistry.friendKeysFor(snap.userId)?.x25519Pub != null
                Radar3.StopFriend(
                    id = snap.userId.toHex(),
                    hasKey = hasKey,
                    seenAgo = (nowMs - snap.lastSeenMs) / 1000L,
                    lastCoordsTxAt = locLastCoordsTxAtSec[snap.userId],
                )
            }
        val byId = peerRegistry.snapshots().filter { it.isPaired }.associateBy { it.userId.toHex() }
        for (target in Radar3.stopTargets(nowSec, friends)) {
            val peerId = byId[target]?.userId ?: continue
            val xpk = peerRegistry.friendKeysFor(peerId)?.x25519Pub ?: continue
            val frame = locSharing.makeStopFrame(peerId, xpk, nowSec) ?: continue
            relayEngine.enqueueDirectFrame(frame)
            locLastTxAtSec[peerId] = nowSec
            locLastCoordsTxAtSec.remove(peerId)
        }
        gattClient?.nudgeKnownPeers()
        if (netLocClient.isEnabled()) {
            val stopFriends = peerRegistry.snapshots()
                .filter { it.isPaired }
                .map { snap ->
                    NetLocProtocol.StopFriend(
                        idHex = snap.userId.toHex(),
                        hasKey = peerRegistry.friendKeysFor(snap.userId)?.x25519Pub != null,
                        lastCoordsPutAt = netLastCoordsPutAtSec[snap.userId],
                    )
                }
            val stopReqs = NetLocProtocol.netStopTargets(nowSec, stopFriends).mapNotNull { idHex ->
                val peerId = byId[idHex]?.userId ?: return@mapNotNull null
                val xpk = peerRegistry.friendKeysFor(peerId)?.x25519Pub ?: return@mapNotNull null
                netLastPutAtSec[peerId] = nowSec
                netLastCoordsPutAtSec.remove(peerId)
                locSharing.makeNetStopRequest(peerId, xpk, nowSec)
            }
            if (stopReqs.isNotEmpty()) {
                workerExecutor.executeSafe {
                    for (req in stopReqs) netLocClient.putMailbox(req)
                }
            }
        }
    }

    private fun isNetworkOnline(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return false
        val network = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(network) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }

    /** NET-LOC §NET: foreground-only blind-mailbox PUT/GET evaluated off the main thread. */
    internal fun runNetLocationTick(nowSec: Long = System.currentTimeMillis() / 1000L) {
        if (!isTransportRunning || !appInForeground || !netLocClient.isEnabled() || !isNetworkOnline()) return
        val snapshots = peerRegistry.snapshots().filter { it.isPaired }
        if (snapshots.isEmpty()) return
        if (!netSyncRunning.compareAndSet(false, true)) return

        val sharing = isLocationSharingEnabled()
        val ownFix = ownRadarFix(nowSec)
        val nowMs = System.currentTimeMillis()
        val netOwnFix = ownFix?.fix?.let {
            NetLocProtocol.OwnFix(ageSec = it.age.toDouble(), accuracyM = it.accuracyM)
        }

        val accepted = workerExecutor.executeSafe {
            try {
                var gotUpdate = false
                for (snap in snapshots) {
                    val xpk = peerRegistry.friendKeysFor(snap.userId)?.x25519Pub ?: continue
                    val friendInBle = snap.lastSeenMs > 0L &&
                        (nowMs - snap.lastSeenMs) in 0L..(Radar3.PROXIMITY_WINDOW_SEC * 1000L)
                    val decision = NetLocProtocol.netDecision(
                        NetLocProtocol.NetDecisionInput(
                            now = nowSec,
                            netEnabled = netLocClient.isEnabled(),
                            online = true,
                            appForeground = appInForeground,
                            friendHasKey = true,
                            friendInBle = friendInBle,
                            sharingEnabled = sharing,
                            radarOpen = radarOpen,
                            netReqUntil = netLocClient.reqUntil(snap.userId),
                            ownFix = netOwnFix,
                            lastPutAt = netLastPutAtSec[snap.userId],
                            lastGetAt = netLastGetAtSec[snap.userId],
                        ),
                    )
                    if (decision.put != null) {
                        val req = locSharing.makeNetPutRequest(
                            peerId = snap.userId,
                            peerX25519Pub32 = xpk,
                            nowSec = nowSec,
                            locFlags = decision.put.flags,
                            lat = if (decision.put.coords) ownFix?.lat else null,
                            lon = if (decision.put.coords) ownFix?.lon else null,
                            accuracyM = if (decision.put.coords) ownFix?.fix?.accuracyM else null,
                        )
                        if (req != null) {
                            val status = netLocClient.putMailbox(req)
                            if (status in 200..299) {
                                netLastPutAtSec[snap.userId] = nowSec
                                if (decision.put.coords) netLastCoordsPutAtSec[snap.userId] = nowSec
                            }
                        }
                    }
                    if (decision.get) {
                        var anyResponded = false
                        for (path in locSharing.netMailboxPaths(snap.userId, xpk, nowSec)) {
                            val resp = netLocClient.getMailboxWithStatus(path)
                            if (resp.responded) anyResponded = true
                            val body = resp.body ?: continue
                            when (netLocClient.processFetchedBodyResult(locSharing, snap.userId, xpk, body, nowSec)) {
                                is NetLocClient.FetchResult.Updated -> {
                                    gotUpdate = true
                                    break
                                }
                                is NetLocClient.FetchResult.Unchanged -> break
                                NetLocClient.FetchResult.Rejected -> Unit
                            }
                        }
                        if (anyResponded) {
                            netLastGetAtSec[snap.userId] = nowSec
                        } else {
                            // Persistent 5xx/timeout: back off 15 s (without extending 60 s sharing poll).
                            val interval = if (radarOpen) {
                                NetLocProtocol.GET_INTERVAL_SEC
                            } else {
                                NetLocProtocol.REQ_POLL_INTERVAL_SEC
                            }
                            netLastGetAtSec[snap.userId] = nowSec - (interval - NetLocProtocol.GET_INTERVAL_SEC)
                        }
                    }
                }
                if (gotUpdate && radarOpen) {
                    mainHandler.post { notifyUi() }
                }
            } finally {
                netSyncRunning.set(false)
            }
        }
        if (!accepted) netSyncRunning.set(false)
    }

    /** RADAR-3 §4: evaluated per paired friend on every 1 s tick (rate-limited inside Radar3). */
    internal fun runLocationSharingTick(nowSec: Long = System.currentTimeMillis() / 1000L) {
        if (!isTransportRunning) return
        val snapshots = peerRegistry.snapshots().filter { it.isPaired }
        if (snapshots.isEmpty()) {
            runRadar6FindTick(nowSec)
            return
        }
        val sharing = isLocationSharingEnabled()
        val ownFix = ownRadarFix(nowSec)
        val backgroundLocation = canShareLocationInBackground()
        val nowMs = System.currentTimeMillis()
        locSharing.pruneExpired(nowSec)
        // RADAR-6 §Find: stale REQ timestamps no longer affect the 2 s answer floor.
        lastReqAt.pruneOlderThan(nowSec, Radar6.FIND_REQ_MAX_AGE_SEC)
        var sentAny = false
        for (snap in snapshots) {
            val xpk = peerRegistry.friendKeysFor(snap.userId)?.x25519Pub ?: continue
            val decision = Radar3.senderDecision(
                now = nowSec,
                sharingEnabled = sharing,
                radarOpen = radarOpen,
                appForeground = appInForeground,
                backgroundLocation = backgroundLocation,
                friendHasKey = true,
                friendSeenAgo = (nowMs - snap.lastSeenMs) / 1000L,
                lastTxAt = locLastTxAtSec[snap.userId],
                reqUntil = locSharing.entry(snap.userId)?.reqUntil,
                ownFix = ownFix?.fix,
                lastReqAt = lastReqAt.at(snap.userId),
            )
            if (!decision.send) continue
            val frame = locSharing.makeFrame(
                peerId = snap.userId,
                peerX25519Pub32 = xpk,
                nowSec = nowSec,
                locFlags = decision.flags,
                lat = if (decision.coords) ownFix?.lat else null,
                lon = if (decision.coords) ownFix?.lon else null,
                accuracyM = if (decision.coords) ownFix?.fix?.accuracyM else null,
            ) ?: continue
            relayEngine.enqueueDirectFrame(frame)
            locLastTxAtSec[snap.userId] = nowSec
            if (decision.coords) locLastCoordsTxAtSec[snap.userId] = nowSec
            sentAny = true
            // §7: no ids/coordinates in logs.
            appendLog("TX LOC flags=${decision.flags} coords=${decision.coords}")
        }
        if (sentAny) gattClient?.nudgeKnownPeers()
        runRadar6FindTick(nowSec)
    }

    // --- RADAR-6 §Find (Phase 2): REQ cadence, high-accuracy GPS, vibration, state machine ---

    override fun startRadar6Find(peerId: Bytes8) {
        if (!isTransportRunning) {
            appendLog("Find ignored: transport stopped")
            return
        }
        findPeer = peerId
        findLastRssi = null
        findWarmerColder = Radar6FindController.WarmerColder.NONE
        radar6Turn.clear()
        turnPeer = null
        val nowSec = System.currentTimeMillis() / 1000L
        radar6Find.enter(peerId.toHex(), nowSec)
        // Take the location FGS type while Find needs GPS, then switch to the 1 s high-accuracy mode.
        startForegroundCompat()
        setFindGpsMode(true)
        // First tick: the controller always requests a LOC on the first tick of a session.
        runRadar6FindTick(nowSec)
        gattClient?.nudgeKnownPeers()
        // §7: no ids or coordinates in logs.
        appendLog("Find started")
        notifyUi()
    }

    override fun stopRadar6Find() {
        if (findPeer == null && !radar6Find.isActive) return
        radar6Find.exit()
        findPeer = null
        radar6Turn.clear()
        turnPeer = null
        findLastRssi = null
        findWarmerColder = Radar6FindController.WarmerColder.NONE
        setFindGpsMode(false)
        appendLog("Find stopped")
        notifyUi()
    }

    // --- LOC-RSSI-EST C2: body-turn capture (RAM only; a cone, never a position) ---

    override fun startRadar6Turn(peerId: Bytes8) {
        if (findPeer != peerId) return
        turnPeer = peerId
        radar6Turn.start(System.currentTimeMillis() / 1000.0)
        // §7: no ids or coordinates in logs.
        appendLog("Turn capture started")
    }

    override fun stopRadar6Turn() {
        if (turnPeer == null) return
        radar6Turn.stop()
        appendLog("Turn capture stopped")
    }

    override fun addRadar6TurnSample(peerId: Bytes8, headingDeg: Double, rssiDbm: Int) {
        if (turnPeer != peerId) return
        radar6Turn.add(
            headingDeg = headingDeg,
            rssiDbm = rssiDbm.toDouble(),
            atSec = System.currentTimeMillis() / 1000.0,
        )
    }

    override fun radar6TurnEstimate(): RssiEst.TurnEstimate? {
        if (turnPeer == null) return null
        return radar6Turn.estimate(System.currentTimeMillis() / 1000.0)
    }

    override fun radar6TurnProgress(): Radar6TurnProgress? {
        if (turnPeer == null) return null
        val progress = radar6Turn.progress(System.currentTimeMillis() / 1000.0) ?: return null
        return Radar6TurnProgress(
            samples = progress.samples,
            targetSamples = progress.targetSamples,
            coverageDeg = progress.coverageDeg,
        )
    }

    /** One Find update: r6 plot -> controller.tick -> REQ / vibrate. Runs after the LOC loop. */
    private fun runRadar6FindTick(nowSec: Long) {
        val peerId = findPeer ?: return
        if (!radar6Find.isActive) return
        val snap = peerRegistry.snapshots().firstOrNull { it.userId == peerId }
        findLastRssi = snap?.filteredRssiDbm
        refreshRssiEstInputs()
        val own = ownRadarFix(nowSec)
        val ownFix = own?.let { Radar6.OwnFix(it.lat, it.lon, it.fix.accuracyM, it.fix.age) }
        val fusedState = fusedPlotFor(
            peerId = peerId,
            peerIdHex = peerId.toHex(),
            nowSec = nowSec,
            ownFix = ownFix,
            ownHistory = radar6History.ownHistory(),
            rssiDistanceM = snap?.distanceM,
        )
        val plot = fusedState.plot
        val actions = when (plot) {
            is Radar6Plot.Point -> radar6Find.tick(
                nowSec = nowSec,
                distanceM = plot.distanceM,
                haloM = plot.haloM,
                rssiDbm = findLastRssi?.toInt(),
                labelKind = plot.labelKind,
            )
            is Radar6Plot.ListEntry -> radar6Find.tick(
                nowSec = nowSec,
                distanceM = plot.distanceM,
                haloM = null,
                rssiDbm = findLastRssi?.toInt(),
                labelKind = null,
            )
        }
        findWarmerColder = actions.warmerColder
        if (actions.requestLoc) sendRadar6FindRequest(peerId, nowSec)
        if (actions.shouldVibrate) vibrateRadar6Find()
    }

    /** §Find (no wire change): one FLAG_REQ|NOFIX LOC to the found friend only. No ids in logs. */
    private fun sendRadar6FindRequest(peerId: Bytes8, nowSec: Long) {
        val xpk = peerRegistry.friendKeysFor(peerId)?.x25519Pub ?: return
        val flags = Radar3.FLAG_REQ or Radar3.FLAG_NOFIX
        val frame = locSharing.makeFrame(
            peerId = peerId,
            peerX25519Pub32 = xpk,
            nowSec = nowSec,
            locFlags = flags,
        ) ?: return
        relayEngine.enqueueDirectFrame(frame)
        gattClient?.nudgeKnownPeers()
        appendLog("TX LOC flags=$flags coords=false")
        // RADAR-6 B1: a Find REQ is NOT a coordinate TX. Writing locLastTxAtSec here would make
        // Radar3.senderDecision see a fresh lastTxAt and starve our own coordinate answers.
    }

    /** Short 30 ms tick; guarded by the (normal) VIBRATE permission and device capability. */
    private fun vibrateRadar6Find() {
        if (checkSelfPermission(Manifest.permission.VIBRATE) != PackageManager.PERMISSION_GRANTED) return
        val vibrator = getSystemService(Vibrator::class.java) ?: return
        if (!vibrator.hasVibrator()) return
        try {
            vibrator.vibrate(VibrationEffect.createOneShot(30L, VibrationEffect.DEFAULT_AMPLITUDE))
        } catch (_: Exception) {
            // Vibrator can disappear (battery saver, OEM policy); Find continues silently.
        }
    }
    /** CAL-1: Track active foreground/screen-on BLE scanning for the >=30 s window gate. */
    fun setAppForeground(inForeground: Boolean) {
        appInForeground = inForeground
        syncForegroundScanAccounting()
        // ANNOUNCE-SYNC-ANDROID: coming back to the app is a pull trigger. The 2 s crowd tick also calls
        // the sync pass, but it only runs while the BLE transport is running — and an organizer
        // announcement must not require Bluetooth to be on. This makes every resume fetch the feed once,
        // which is exactly the moment the user is looking at the Announcements screen.
        if (inForeground) scheduleDeviceSync(force = true)
        // RADAR-3 §3.1: promote to the location FGS type only while the UI is visible, so a
        // background process restart can never trigger an Android 14 SecurityException.
        if (inForeground && isTransportRunning && isLocationSharingEnabled()) {
            startForegroundCompat()
        }
    }

    private fun syncForegroundScanAccounting() {
        stageWidgetStore.setForegroundScanning(appInForeground && isTransportRunning)
    }



    fun updateDisplayName(name: String): org.linkup.app.protocol.UsernameValidationResult {
        val res = identityStore.updateDisplayNameValidated(name)
        if (res is org.linkup.app.protocol.UsernameValidationResult.Valid) {
            appendLog("Display name updated: ${res.value}")
            notifyUi()
        }
        return res
    }

    fun completeUsernameOnboarding(name: String): org.linkup.app.protocol.UsernameValidationResult {
        val res = identityStore.completeUsernameOnboarding(name)
        if (res is org.linkup.app.protocol.UsernameValidationResult.Valid) {
            appendLog("Username onboarding complete: ${res.value}")
            notifyUi()
        }
        return res
    }

    /**
     * AUDIT-2 (e9d18722): imports a scanned `linkup://pair` / `linkup://org` link.
     *
     * An organizer key is NEVER added silently: the result carries [QrImportOutcome.orgKeyConfirmation]
     * and the key table is only touched once the attendee calls [confirmOrgKeyImport]. Re-scanning the
     * same key is reported as already added; a different key under an existing key_id asks explicitly
     * whether it replaces the saved organizer.
     */
    fun importQrUri(uri: String): QrImportOutcome {
        return when (val res = QrPayloadCodec.parse(uri)) {
            is QrParseResult.Error -> {
                appendLog("QR reject: ${res.message}")
                QrImportOutcome(ReleaseWording.INVALID_LINK_ERROR, isError = true)
            }
            is QrParseResult.Ok -> when (val p = res.payload) {
                is QrPayload.FriendPair -> when (val decision = QrScanPolicy.decide(p, ownUserId)) {
                    FriendQrDecision.OwnCode -> {
                        appendLog("QR reject: own code")
                        QrImportOutcome(ReleaseWording.OWN_QR_CODE, isError = true)
                    }
                    FriendQrDecision.V1NeedsUpdate -> {
                        // AUDIT-3: v1 has no LOW-2 keys; adding it creates a friend with no direction.
                        appendLog("QR reject: v1 code")
                        QrImportOutcome(ReleaseWording.UPDATE_LINKUP_FRIEND, isError = true)
                    }
                    is FriendQrDecision.PairV2 -> {
                        val payload = decision.payload
                        val waiting = QrImportOutcome(
                            "Request sent to ${payload.displayName} \u2014 waiting for verification code\u2026",
                            isError = false,
                        )
                        when (pairingEngine.scanDecision(payload.userId, requireNotNull(payload.qrToken))) {
                            PairingScanDecision.ALREADY_RESPONDING -> {
                                // QR-PAIR-FIX: the friend's request is already on screen; answering it pairs both ways.
                                appendLog("QR scan ignored: already answering ${payload.userId.shortHex()}")
                                return QrImportOutcome(
                                    "${payload.displayName} is already adding you. Compare the code on both phones.",
                                    isError = false,
                                )
                            }
                            PairingScanDecision.ALREADY_WAITING -> {
                                // QR-PAIR-FIX: same QR scanned twice. Restarting would orphan the first request.
                                gattClient?.requestUrgentPairingDelivery(payload.userId)
                                appendLog("QR scan ignored: FRIEND_REQ already pending -> ${payload.userId.shortHex()}")
                                return waiting
                            }
                            PairingScanDecision.START -> Unit
                        }
                        // A dead or superseded request (older QR, other friend) must not leave after the new one.
                        pairingEngine.outboundReqMsgId()?.let { relayEngine.removeQueuedFrame(it) }
                        val reqFrame = pairingEngine.initiateFromV2Qr(payload, identityStore.getDisplayName())
                        relayEngine.enqueueDirectFrame(reqFrame)
                        gattClient?.nudgeKnownPeers()
                        // QR-PAIR-FIX: the initiator has usually not IDENTITY-read the responder yet either, so the
                        // nudge found nobody and the request waited behind the unknown-peer backoff / identity
                        // throttle while the 30 s FRIEND_ACK timer ran. Same urgent window as FRIEND_ACK.
                        gattClient?.requestUrgentPairingDelivery(payload.userId)
                        appendLog("Sent FRIEND_REQ (v2) -> ${payload.userId.shortHex()}")
                        notifyUi()
                        waiting
                    }
                }
                is QrPayload.OrgKey -> when (val ev = orgKeyImport.requestImport(p.keyId, p.publicKey, p.label)) {
                    is OrgKeyImportEvent.NeedsConfirmation -> {
                        appendLog("QR organizer key ${OrgKeyFingerprint.of(p.publicKey)} - waiting for confirmation")
                        QrImportOutcome("", isError = false, orgKeyConfirmation = ev.prompt)
                    }
                    is OrgKeyImportEvent.Applied -> {
                        appendLog(ev.message)
                        notifyUi()
                        QrImportOutcome(ev.message, isError = ev.isError)
                    }
                }
            }
        }
    }

    /** Applies the organizer key the attendee just confirmed in the dialog. */
    fun confirmOrgKeyImport(): QrImportOutcome {
        val ev = orgKeyImport.confirmPending()
        appendLog(ev.message)
        notifyUi()
        return QrImportOutcome(ev.message, isError = ev.isError)
    }

    /** Drops a pending organizer key import; nothing is stored or persisted. */
    fun cancelOrgKeyImport(): Boolean {
        val cancelled = orgKeyImport.cancelPending()
        if (cancelled) appendLog("Organizer key import cancelled")
        return cancelled
    }


    fun sendMessage(dstUserId: Bytes8, text: String): LinkUpFrame {
        val frame = relayEngine.originateMessage(dstUserId = dstUserId, text = text, needsReceipt = true)
        val dstLabel = peerRegistry.resolveDisplayName(dstUserId) ?: dstUserId.shortHex()
        conversationStore.addMessage(
            DeliveredMessageItem(
                msgId = frame.msgId,
                text = text,
                hopTraceDisplay = "me \u2192 $dstLabel",
                timestampMs = System.currentTimeMillis(),
                isOutgoing = true,
                peerUserId = dstUserId,
                deliveryStatus = MessageDeliveryStatus.SENDING,
                ttlSec = frame.ttlSec,
            )
        )
        notifyUi()
        return frame
    }

    /**
     * MSG-STATUS (489508d2): Retries a not-delivered outgoing message with a fresh msg_id & TTL,
     * resetting its bubble status cleanly back to "Sending...".
     */
    fun retryMessage(oldMsgId: Bytes8): LinkUpFrame? {
        val existing = conversationStore.findByMsgId(oldMsgId) ?: return null
        val peerId = existing.peerUserId ?: return null
        if (!existing.isOutgoing) return null
        val frame = relayEngine.originateMessage(dstUserId = peerId, text = existing.text, needsReceipt = true)
        conversationStore.replaceForRetry(
            oldMsgId = oldMsgId,
            newMsgId = frame.msgId,
            newTimestampMs = System.currentTimeMillis(),
            newTtlSec = frame.ttlSec,
        )
        notifyUi()
        return frame
    }

    /**
     * LOW-3 (edc5db89): Remove paired friend identity and local pairing keys from this phone.
     * Deletes local message history ONLY when [deleteMessages] is true.
     * Keeps the §6.1 persisted dedup set intact so old messages never replay.
     */
    fun removeFriend(peerUserId: Bytes8, deleteMessages: Boolean): FriendRemovalResult {
        // RADAR-3 §3: tell the friend to forget our fix, then erase their cache entry.
        val xpk = peerRegistry.friendKeysFor(peerUserId)?.x25519Pub
        if (xpk != null) {
            val nowSec = System.currentTimeMillis() / 1000L
            locSharing.makeStopFrame(peerUserId, xpk, nowSec)?.let { relayEngine.enqueueDirectFrame(it) }
            gattClient?.nudgeKnownPeers()
            if (netLocClient.isEnabled()) {
                locSharing.makeNetStopRequest(peerUserId, xpk, nowSec)?.let { req ->
                    workerExecutor.executeSafe { netLocClient.putMailbox(req) }
                }
            }
        }
        locSharing.forgetPeer(peerUserId)
        locLastTxAtSec.remove(peerUserId)
        locLastCoordsTxAtSec.remove(peerUserId)
        netLocClient.forgetPeer(peerUserId)
        netLastPutAtSec.remove(peerUserId)
        netLastCoordsPutAtSec.remove(peerUserId)
        netLastGetAtSec.remove(peerUserId)

        val result = FriendDeletionCoordinator.removeFriend(
            peerRegistry = peerRegistry,
            conversationStore = conversationStore,
            peerUserId = peerUserId,
            deleteMessages = deleteMessages,
            // PAIR-ONCE-BROKEN (7a355ed6): unpairing must also release the pairing state this peer
            // created, or the same QR payload is refused `used_token` / `prompt_busy` forever.
            pairingReset = { peer -> if (::pairingEngine.isInitialized) pairingEngine.onFriendUnpaired(peer) },
        )
        appendLog(
            "Removed friend ${peerUserId.shortHex()} (existed=${result.friendRemoved}, " +
                "deleteMessages=$deleteMessages, deletedMsgs=${result.deletedMessagesCount})",
        )
        notifyUi()
        return result
    }

    /**
     * LOW-7 (d33b313e): Delete local message history for [peerUserId] only.
     * Keeps paired friendship/keys and keeps the §6.1 persisted dedup set intact.
     */
    fun deleteConversation(peerUserId: Bytes8): Int {
        val friendName = peerRegistry.resolveDisplayName(peerUserId) ?: ""
        val removed = conversationStore.deleteConversation(peerUserId, friendName)
        appendLog("Deleted local conversation with ${peerUserId.shortHex()} ($removed msgs)")
        notifyUi()
        return removed
    }

    /**
     * LOW-7 (d33b313e): Delete all local message histories from this phone only.
     * Keeps paired friendships/keys and keeps the §6.1 persisted dedup set intact.
     */
    fun deleteAllConversations(): Int {
        val removed = conversationStore.deleteAllConversations()
        appendLog("Deleted all local conversations ($removed msgs)")
        notifyUi()
        return removed
    }

    fun hasOrganizerSigningKey(): Boolean = synchronized(messagesLock) {
        unlockedOrganizerSigningKey != null
    }

    fun unlockedOrganizerKeyLabel(): String? = synchronized(messagesLock) {
        unlockedOrganizerSigningKey?.let { (kid, _) ->
            orgKeyStore.get(kid)?.label ?: "Organizer #$kid"
        }
    }

    // --- LOW-6 Map Issue Reports (b5f734cf) ---

    sealed class MapReportSendResult {
        data class Sent(val reportId: Bytes8) : MapReportSendResult()
        data class RateLimited(val message: String) : MapReportSendResult()
        data class InvalidLocation(val message: String) : MapReportSendResult()
    }

    fun canSendMapReportNow(nowSec: Long = System.currentTimeMillis() / 1000L): Boolean =
        ReportProtocol.canSendReport(reportKeyStore.ownReportTimes(nowSec), nowSec)

    fun sendMapReport(
        category: ReportCategory,
        lat: Double,
        lon: Double,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): MapReportSendResult {
        if (!ReportProtocol.inBounds(lat, lon)) {
            return MapReportSendResult.InvalidLocation("You need to be inside the festival area to report.")
        }
        if (!canSendMapReportNow(nowSec)) {
            return MapReportSendResult.RateLimited("Try again in a few minutes.")
        }
        val seed = reportKeyStore.getOrCreateSeed32()
        val msgId = Bytes8.randomMsgId()
        val frame = ReportProtocol.buildReportFrame(
            seed32 = seed,
            msgId = msgId,
            createdAt = nowSec,
            category = category,
            lat = lat,
            lon = lon,
        )
        ReportProtocol.extractVerifiedEvent(frame)?.let { reportStore.apply(it) }
        reportKeyStore.recordOwnReportTime(nowSec)
        relayEngine.enqueueSignedBroadcast(frame)
        // DEVICE-API (§6): the very same signed bytes go to the organizer desk when the user shares
        // reports. Captured before the UI is told, so an app kill right after filing loses nothing.
        captureReportForSync(frame)
        notifyUi()
        return MapReportSendResult.Sent(msgId)
    }

    fun sendMapReportVote(
        reportIdHex: String,
        yes: Boolean,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): Boolean {
        val snap = reportStore.snapshot(reportIdHex, nowSec) ?: return false
        if (snap.reporterSrcId == reportKeyStore.anonymousSrcIdHex()) return false
        if (reportStore.hasVoted(reportIdHex, reportKeyStore.anonymousSrcIdHex())) return false
        val reportId = runCatching { Bytes8.fromHex(reportIdHex) }.getOrNull() ?: return false
        val ttl = ReportProtocol.voteTtlSec(snap.expiresAt, nowSec)
        val frame = ReportProtocol.buildVoteFrame(
            seed32 = reportKeyStore.getOrCreateSeed32(),
            msgId = Bytes8.randomMsgId(),
            createdAt = nowSec,
            ttlSec = ttl,
            reportId = reportId,
            yes = yes,
        )
        ReportProtocol.extractVerifiedEvent(frame)?.let { reportStore.apply(it) }
        reportKeyStore.markPrompted(reportIdHex, snap.expiresAt, nowSec)
        relayEngine.enqueueSignedBroadcast(frame)
        captureReportForSync(frame)
        notifyUi()
        return true
    }

    fun sendMapReportResolve(
        reportIdHex: String,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): Boolean {
        val (keyId, seed) = synchronized(messagesLock) { unlockedOrganizerSigningKey } ?: return false
        val reportId = runCatching { Bytes8.fromHex(reportIdHex) }.getOrNull() ?: return false
        val frame = ReportProtocol.buildResolveFrame(
            orgSeed32 = seed,
            keyId = keyId,
            msgId = Bytes8.randomMsgId(),
            createdAt = nowSec,
            reportId = reportId,
        )
        ReportProtocol.extractVerifiedEvent(frame)?.let { reportStore.apply(it) }
        relayEngine.enqueueSignedBroadcast(frame)
        notifyUi()
        return true
    }

    fun activeMapReportsSnapshot(nowSec: Long = System.currentTimeMillis() / 1000L): List<ReportSnapshot> =
        reportStore.visibleReports(nowSec)

    fun mapReportSnapshot(reportIdHex: String, nowSec: Long = System.currentTimeMillis() / 1000L): ReportSnapshot? =
        reportStore.snapshot(reportIdHex, nowSec)

    fun isOwnMapReport(report: ReportSnapshot): Boolean =
        report.reporterSrcId == reportKeyStore.anonymousSrcIdHex()

    fun hasVotedOnMapReport(reportIdHex: String): Boolean =
        reportStore.hasVoted(reportIdHex, reportKeyStore.anonymousSrcIdHex())

    fun markMapReportPrompted(report: ReportSnapshot, nowSec: Long = System.currentTimeMillis() / 1000L) {
        reportKeyStore.markPrompted(report.id, report.expiresAt, nowSec)
    }

    fun nextPromptableMapReport(
        lat: Double,
        lon: Double,
        nowSec: Long = System.currentTimeMillis() / 1000L,
    ): ReportSnapshot? {
        val ownSrc = reportKeyStore.anonymousSrcIdHex()
        val visible = reportStore.visibleReports(nowSec)
        return visible
            .filter { r ->
                val dist = ReportProtocol.distanceM(lat, lon, r.lat, r.lon)
                ReportProtocol.shouldPrompt(
                    status = r.status,
                    distanceM = dist,
                    isOwnReport = r.reporterSrcId == ownSrc,
                    alreadyVoted = reportStore.hasVoted(r.id, ownSrc),
                    alreadyPrompted = reportKeyStore.isPrompted(r.id, nowSec),
                )
            }
            .minByOrNull { r -> ReportProtocol.distanceM(lat, lon, r.lat, r.lon) }
    }

    /**
     * Unlocks the organizer compose capability only if [seed32Hex] derives a public key
     * present in [orgKeyStore] (LOW-5).
     */
    fun unlockOrganizerSigningKey(seed32Hex: String): String {
        val cleaned = seed32Hex.trim().lowercase(Locale.US)
        val seed32 = runCatching { cleaned.hexToBytes() }.getOrNull()
        if (seed32 == null || seed32.size != 32) {
            return "Error: ${ReleaseWording.INVALID_ORGANIZER_KEY}"
        }
        val derivedPk = Ed25519Crypto.publicKeyFromSeed(seed32)
        val matched = orgKeyStore.all().firstOrNull { it.publicKey.contentEquals(derivedPk) }
            ?: return "Error: ${ReleaseWording.ORGANIZER_KEY_NOT_RECOGNIZED}"
        synchronized(messagesLock) {
            unlockedOrganizerSigningKey = matched.keyId to seed32
        }
        appendLog("Organizer compose unlocked for key #${matched.keyId} (${matched.label})")
        notifyUi()
        return "Unlocked ${matched.label}"
    }

    fun lockOrganizerSigningKey() {
        synchronized(messagesLock) {
            unlockedOrganizerSigningKey = null
        }
        notifyUi()
    }

    /** Signs & broadcasts a §5.3 ALERT BCAST using the unlocked organizer key (LOW-5). */
    fun sendOrganizerAnnouncement(alertText: String): LinkUpFrame? {
        val keyPair = synchronized(messagesLock) { unlockedOrganizerSigningKey } ?: return null
        return originateAndRecordAlert(keyId = keyPair.first, seed32 = keyPair.second, alertText = alertText)
    }

    internal fun originateAndRecordAlert(keyId: Int, seed32: ByteArray, alertText: String): LinkUpFrame {
        val frame = relayEngine.originateSignedBroadcast(
            keyId = keyId,
            seed32 = seed32,
            kind = BcastKind.ALERT,
            bodyUtf8 = alertText,
        )
        val label = orgKeyStore.get(keyId)?.label ?: "Organizer #$keyId"
        synchronized(messagesLock) {
            deliveredBroadcasts.add(
                DeliveredBroadcastItem(
                    msgId = frame.msgId,
                    kind = BcastKind.ALERT,
                    body = alertText,
                    organizerLabel = label,
                    hopTraceDisplay = "me ($label)",
                    timestampMs = System.currentTimeMillis(),
                )
            )
            readBroadcastIds.add(frame.msgId)
        }
        notifyUi()
        return frame
    }

    fun setActiveStage(stageName: String) {
        if (stageName.isBlank()) return
        activeStageName = stageName
        appendLog("Active HLL stage set: $stageName")
        notifyUi()
    }

    fun resetPassiveCrowdCounter() {
        stageWidgetStore.resetPassiveCrowd()
        closeRingCrowd.reset()
        crowdLevelHysteresis.reset()
        advertBatcher.clear()
        localCrowdLevel = null
        logV1.hllEstimate(crowdStageName ?: NEARBY_SCOPE, 0)
        persistAndRefreshWidget()
        appendLog("Passive HLL crowd counter reset (0 devices)")
        notifyUi()
    }

    fun clearEventLog() {
        logV1.store.clear()
        synchronized(messagesLock) {
            transportLogs.clear()
        }
        appendLog("LOG-v1 file cleared")
        notifyUi()
    }

    fun logV1Summary(): Pair<Int, Long> =
        logV1.store.lineCount() to logV1.store.sizeBytes()

    fun crowdTotalEstimate(): TotalCrowdEstimate =
        stageWidgetStore.windowedAggregator.estimateTotalUnique().first

    fun crowdPeopleEstimate(): PeopleEstimate =
        stageWidgetStore.windowedAggregator.estimateTotalUnique().second

    /** CAL-3: stage whose polygon contains the latest fresh location fix, or `null` ("near you"). */
    fun crowdStageName(): String? = crowdStageName

    /** CAL-3: fused crowd level (fresh organizer stage level < 15 min wins, else local close ring). */
    fun fusedCrowdLevel(nowSec: Long = System.currentTimeMillis() / 1000L): FusedCrowdLevel? {
        val stage = crowdStageName
        val orgCard = if (stage != null) {
            stageWidgetStore.snapshot(nowSec).firstOrNull { it.stage == stage }
        } else {
            null
        }
        return FusedCrowdLevel.fuse(
            organizerLevel = orgCard?.organizerCrowd,
            organizerUpdatedAtSec = orgCard?.createdAt?.takeIf { it > 0L },
            localLevel = localCrowdLevel,
            nowSec = nowSec,
        )
    }

    private fun geofencedStageName(nowMs: Long): String? {
        val loc = lastLocation ?: return null
        val ageSec = (nowMs - loc.time) / 1000L
        if (ageSec < 0L || ageSec > CrowdLevelConstants.CAL3.maxLocationAgeSec) return null
        return stageGeofence?.stageName(loc.latitude, loc.longitude)
    }

    private fun refreshCrowdWindow() {
        val nowMs = System.currentTimeMillis()
        val nowSec = nowMs / 1000L
        val stage = geofencedStageName(nowMs)
        crowdStageName = stage

        val batch = advertBatcher.drain()
        val scope = stage ?: NEARBY_SCOPE
        for (advert in batch) {
            stageWidgetStore.observePassiveDevice(scope, advert.deviceId, advert.seenAtSec)
            if (CrowdLevelModel.isInCloseRing(advert.rssi)) {
                closeRingCrowd.add(advert.deviceId, advert.seenAtSec)
            }
        }

        val people = crowdPeopleEstimate()
        val rawLevel = if (!people.available) {
            null
        } else {
            val closeCount = Math.round(closeRingCrowd.estimate(nowSec)).toInt()
            CrowdLevelModel.level(closeCount)
        }
        localCrowdLevel = crowdLevelHysteresis.update(rawLevel, closeRingCrowd.epochOf(nowSec.toDouble()))

        if (batch.isNotEmpty() || nowMs - lastAmbientRefreshMs >= CROWD_REFRESH_MS) {
            lastAmbientRefreshMs = nowMs
            logV1.hllEstimate(scope, people.deviceCount)
            if (nowMs - lastWidgetReloadMs >= WIDGET_RELOAD_MIN_MS) {
                lastWidgetReloadMs = nowMs
                persistAndRefreshWidget()
            }
            notifyUi()
        }
    }

    private fun loadStageGeofence() {
        try {
            val geoJson = assets.open("map/nibiru.geojson").bufferedReader(Charsets.UTF_8).use { it.readText() }
            stageGeofence = StageGeofence.fromGeoJson(geoJson)
        } catch (e: Exception) {
            appendLog("Stage geofence map unavailable: ${e.message}")
        }
    }

    /**
     * AUDIT-4 gate + RADAR-6 §Find high-accuracy mode. The shared controller keeps its normal
     * 2 s cadence; while Find is active this adds a dedicated 1 s GPS/NETWORK request (GPS first)
     * so the arrow and warmer/colder hint update quickly. Defaults are 2000 ms / 0 m.
     */
    @SuppressLint("MissingPermission")
    private fun startPassiveLocationIfPermitted(minTimeMs: Long = 2_000L, minDistanceM: Float = 0f) {
        if (!::sharedLocation.isInitialized) return
        // AUDIT-4: gate GPS on sharing ON or Radar/Map open; never run GPS unconditionally on BLE start.
        sharedLocation.setSharingEnabled(isLocationSharingEnabled())
        if (!findGpsMode) {
            stopFindLocationUpdates()
            return
        }
        if (findGpsListener != null) return
        val fine = LocationPermissionCompat.hasFineLocationPermission(this)
        val coarse = LocationPermissionCompat.hasCoarseLocationPermission(this)
        if (!fine && !coarse) return
        val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return
        val listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                lastLocation = location
                if (location.hasAccuracy()) {
                    radar6History.add(
                        lat = location.latitude,
                        lon = location.longitude,
                        accuracyM = location.accuracy.toDouble(),
                        atSec = location.time / 1000L,
                    )
                }
                if (radarOpen) notifyUi()
            }

            @Deprecated("Deprecated in Android API 29")
            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }
        // GPS_PROVIDER first: Find needs the most accurate fix available (PRIORITY_HIGH_ACCURACY
        // semantics are LocationRequest-level; with LocationManager the equivalent is GPS + 1 s).
        val providers = listOfNotNull(
            if (fine && lm.isProviderEnabled(LocationManager.GPS_PROVIDER)) LocationManager.GPS_PROVIDER else null,
            if (lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER)) LocationManager.NETWORK_PROVIDER else null,
        )
        if (providers.isEmpty()) return
        try {
            for (provider in providers) {
                lm.requestLocationUpdates(provider, minTimeMs, minDistanceM, listener, Looper.getMainLooper())
            }
            findGpsListener = listener
        } catch (e: Exception) {
            appendLog("Find GPS skipped: ${e.message}")
        }
    }

    /** Stops the Find-only listener; the shared controller keeps the normal radar cadence. */
    private fun stopFindLocationUpdates() {
        val listener = findGpsListener ?: return
        try {
            val lm = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
            lm?.removeUpdates(listener)
        } catch (_: Exception) {
            // ignore
        } finally {
            findGpsListener = null
        }
    }

    /** Find ON -> 1 s high-accuracy listener; Find OFF -> back to the default 2 s gate. */
    private fun setFindGpsMode(active: Boolean) {
        findGpsMode = active
        stopFindLocationUpdates()
        startPassiveLocationIfPermitted(minTimeMs = if (active) 1_000L else 2_000L, minDistanceM = 0f)
    }

    private fun stopLocationUpdatesIfRegistered() {
        if (!::sharedLocation.isInitialized) return
        sharedLocation.stopAll()
        stopFindLocationUpdates()
    }

    /**
     * RADAR-3 §3.1 / AUDIT-4: (re)evaluate provider registration after permission grant or toggle.
     */
    fun refreshLocationUpdates() {
        if (!::sharedLocation.isInitialized) return
        sharedLocation.setSharingEnabled(isLocationSharingEnabled())
        sharedLocation.refresh()
    }

    fun stageCardsSnapshot(): List<StageCardState> =
        stageWidgetStore.snapshot()

    private fun loadWidgetSeed() {
        try {
            val json = assets.open("widget-seed.json").bufferedReader(Charsets.UTF_8).use { it.readText() }
            stageWidgetStore.loadSeedJson(json)
            stageWidgetStore.stageNames().firstOrNull()?.let { activeStageName = it }
        } catch (e: Exception) {
            appendLog("Failed reading widget-seed.json: ${e.message}")
        }
    }

    internal fun persistAndRefreshWidget() {
        try {
            val summary = stageWidgetStore.toWidgetSummaryJson()
            getSharedPreferences(LinkUpAppWidgetProvider.PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putString(LinkUpAppWidgetProvider.KEY_STAGES_JSON, summary)
                .apply()
            LinkUpAppWidgetProvider.requestUpdate(this)
        } catch (_: Exception) {
        }
    }


    /** Paired friends sorted by latest sent/received message timestamp descending (iOS parity). */
    fun getSortedPairedFriends(): List<PairedFriendRecord> {
        val friends = peerRegistry.pairedFriendRecords()
        return ConversationSorter.sortPairedFriends(
            friends = friends,
            messages = conversationStore.snapshot(),
            interactionSequenceByPeerId = conversationStore.interactionSequences(),
        )
    }

    /** BUG bed618ec: Active conversations (>= 1 msg) separated from paired friends with no messages. */
    fun getPartitionedConversations(): PartitionedConversationList {
        val friends = peerRegistry.pairedFriendRecords()
        return ConversationSorter.partitionConversationsAndFriends(
            friends = friends,
            messages = conversationStore.snapshot(),
            interactionSequenceByPeerId = conversationStore.interactionSequences(),
        )
    }

    fun getMessagesForPeer(peerUserId: Bytes8, friendName: String): List<DeliveredMessageItem> =
        conversationStore.messagesForPeer(peerUserId, friendName)

    /** F-02: every stored direct message, for the unpaired-sender row derivation. */
    fun getAllMessagesSnapshot(): List<DeliveredMessageItem> = conversationStore.snapshot()


    /** Verified organizer announcements (`BcastKind.ALERT`), newest first (LOW-5). */
    fun getAnnouncementsSnapshot(): List<DeliveredBroadcastItem> = synchronized(messagesLock) {
        deliveredBroadcasts.toList().filter { it.kind == BcastKind.ALERT }.asReversed()
    }

    fun unreadAnnouncementsCount(): Int = synchronized(messagesLock) {
        deliveredBroadcasts.count { it.kind == BcastKind.ALERT && !readBroadcastIds.contains(it.msgId) }
    }

    fun markAnnouncementsRead() {
        val changed = synchronized(messagesLock) {
            var updated = false
            for (b in deliveredBroadcasts) {
                if (b.kind == BcastKind.ALERT && readBroadcastIds.add(b.msgId)) {
                    updated = true
                }
            }
            updated
        }
        if (changed) notifyUi()
    }

    fun getLogsSnapshot(): List<String> = synchronized(messagesLock) {
        transportLogs.toList()
    }

    private fun handleIncomingFrame(fromAddress: String, frameBytes: ByteArray) {
        val senderPeerId = peerRegistry.userIdForAddress(fromAddress)
        logV1.rxFrame(frameBytes, senderPeerId)

        // Optional Demo Obstacle Filter for 2m judging table A -> B -> C proof
        if (senderPeerId != null && peerRegistry.isBlocked(senderPeerId)) {
            logV1.drop(frameBytes, "demo_obstacle", senderPeerId)
            appendLog("Demo obstacle dropped direct RX from ${senderPeerId.shortHex()}")
            return
        }

        currentRxPeerId = senderPeerId
        val outcome = try {
            relayEngine.onReceiveRaw(frameBytes)
        } finally {
            currentRxPeerId = null
        }
        when (outcome) {
            is ReceiveOutcome.Drop -> {
                logV1.drop(frameBytes, outcome.reason.wireName, senderPeerId, extra = outcome.detail)
                appendLog("RX DROP (${outcome.wireLabel}) from $fromAddress (${frameBytes.size} B)")
            }
            is ReceiveOutcome.Relay -> {
                val f = outcome.relayedFrame
                logV1.relayEnqueue(f, senderPeerId, extra = outcome.enqueueDetail)
                appendLog("RX RELAY msg=${f.msgId.shortHex()} type=${f.type} hop=${f.hopCount}/${f.maxHops}")
            }
            is ReceiveOutcome.Deliver -> {
                logV1.deliver(outcome.frame, senderPeerId)
                appendLog("RX DELIVER msg=${outcome.frame.msgId.shortHex()} type=${outcome.frame.type}")
            }
            is ReceiveOutcome.DeliverAndRelay -> {
                logV1.deliver(outcome.deliveredFrame, senderPeerId)
                logV1.relayEnqueue(outcome.relayedFrame, senderPeerId, extra = outcome.enqueueDetail)
                val f = outcome.relayedFrame
                appendLog("RX DELIVER+RELAY msg=${f.msgId.shortHex()} hop=${f.hopCount}/${f.maxHops}")
            }
        }
        notifyUi()
    }

    private fun loadPreloadedOrgKeys(): OrgKeyStore {
        return try {
            val json = assets.open("org_keys.json").bufferedReader(Charsets.UTF_8).use { it.readText() }
            OrgKeyStore.fromJson(json)
        } catch (e: Exception) {
            appendLog("Failed reading org_keys.json: ${e.message}")
            OrgKeyStore()
        }
    }

    fun setActiveChatPeer(peerId: Bytes8?) {
        activeChatPeerId = peerId
    }

    fun isHideNotificationPreview(): Boolean =
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_HIDE_PREVIEW, false)

    fun setHideNotificationPreview(hide: Boolean) {
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().putBoolean(KEY_HIDE_PREVIEW, hide).apply()
        notifyUi()
    }

    fun isNotificationsMuted(): Boolean =
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).getBoolean(KEY_MUTED, false)

    fun setNotificationsMuted(muted: Boolean) {
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).edit().putBoolean(KEY_MUTED, muted).apply()
        notifyUi()
    }

    private fun startForegroundCompat() {
        val notification = Notification.Builder(this, CHANNEL_TRANSPORT)
            .setContentTitle(ReleaseWording.FGS_TITLE)
            .setContentText(ReleaseWording.FGS_TEXT)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setOngoing(true)
            .build()

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val types = foregroundServiceTypes()
                try {
                    startForeground(NOTIFICATION_ID_FOREGROUND, notification, types)
                } catch (e: Exception) {
                    // Android 14+ throws SecurityException when the while-in-use location permission
                    // is not available AT THIS MOMENT (e.g. a START_STICKY restart without the UI),
                    // and API 31+ can throw ForegroundServiceStartNotAllowedException. Fall back to
                    // connectedDevice so the transport always keeps a valid FGS; background TX then
                    // stays gated until the user opens the app again.
                    val refused = types != ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE &&
                        (e is SecurityException ||
                            e is IllegalStateException ||
                            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                                e is ForegroundServiceStartNotAllowedException))
                    if (!refused) throw e
                    Log.w(LOG_TAG, "location FGS type refused: ${e.javaClass.simpleName}")
                    startForeground(
                        NOTIFICATION_ID_FOREGROUND,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                    )
                }
            } else {
                startForeground(NOTIFICATION_ID_FOREGROUND, notification)
            }
        } catch (e: Exception) {
            Log.w(LOG_TAG, "startForeground deferred: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    /**
     * RADAR-3 §3.1: the location FGS type is requested only while the UI is in the foreground,
     * "Share my position" is ON and FINE_LOCATION is granted (Android 14 allows it with
     * while-in-use permission; "Always" is never requested). Otherwise connectedDevice-only.
     */
    private fun foregroundServiceTypes(): Int =
        resolveForegroundServiceTypes(
            sharingEnabled = isLocationSharingEnabled(),
            fineLocationGranted = checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED,
            appForeground = appInForeground,
        )

    @SuppressLint("MissingPermission")
    private fun postOfflineMessageNotification(senderId: Bytes8, rawText: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val senderName = peerRegistry.resolveDisplayName(senderId) ?: senderId.shortHex()
        val preview = NotificationPolicy.formatMessagePreview(rawText, isHideNotificationPreview())
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(MainActivity.EXTRA_OPEN_CONVERSATION_PEER_HEX, senderId.toHex())
            putExtra(MainActivity.EXTRA_OPEN_CONVERSATION_NAME, senderName)
        }
        val reqCode = senderId.toHex().hashCode()
        val pendingIntent = PendingIntent.getActivity(
            this,
            reqCode,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val friendTag = "linkup_msg_${senderId.toHex()}"
        val note = Notification.Builder(this, CHANNEL_MESSAGES)
            .setContentTitle(senderName)
            .setContentText(preview)
            .setStyle(Notification.BigTextStyle().bigText(preview))
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setGroup(friendTag)
            .setOnlyAlertOnce(false)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()
        nm.notify(friendTag, reqCode, note)
    }

    @SuppressLint("MissingPermission")
    private fun postOfflineOrganizerNotification(label: String, body: String, hops: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        val preview = NotificationPolicy.formatMessagePreview(body, isHideNotificationPreview())
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(MainActivity.EXTRA_OPEN_ANNOUNCEMENTS, true)
        }
        val pendingIntent = PendingIntent.getActivity(
            this,
            alertNotificationId.get(),
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val note = Notification.Builder(this, CHANNEL_ORGANIZER)
            .setContentTitle("\u2713 Announcement")
            .setContentText("$preview \u00B7 ${ReleaseWording.ANNOUNCEMENT_NOTIF_FOOTER}")
            .setStyle(Notification.BigTextStyle().bigText("$preview\n${ReleaseWording.ANNOUNCEMENT_NOTIF_FOOTER}"))
            .setSmallIcon(android.R.drawable.ic_dialog_alert)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()
        nm.notify(alertNotificationId.getAndIncrement(), note)
    }

    private fun createNotificationChannels() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val transportChannel = NotificationChannel(
            CHANNEL_TRANSPORT,
            ReleaseWording.FGS_CHANNEL_NAME,
            NotificationManager.IMPORTANCE_LOW,
        )
        val messagesChannel = NotificationChannel(
            CHANNEL_MESSAGES,
            "Messages",
            NotificationManager.IMPORTANCE_HIGH,
        )
        val orgChannel = NotificationChannel(
            CHANNEL_ORGANIZER,
            "Official Announcements",
            NotificationManager.IMPORTANCE_HIGH,
        )
        nm.createNotificationChannel(transportChannel)
        nm.createNotificationChannel(messagesChannel)
        nm.createNotificationChannel(orgChannel)
    }

    private fun emitRelayStatsSnapshot() {
        val engineStats = relayEngine.statsSnapshot()
        val transportCounters = gattClient?.relayTransportCountersSnapshot() ?: RelayTransportCounters()
        val stats = RelayStats.from(
            engineStats,
            transportCounters,
            locTx = locSharing.locTxCount,
            locRx = locSharing.locRxCount,
            locDrop = locSharing.locDropCount,
            netlocPut = locSharing.netlocPutCount,
            netlocGet = netLocClient.netlocGetCount,
            netlocRx = locSharing.netlocRxCount,
            netlocDrop = locSharing.netlocDropCount,
            findSessions = radar6Find.sessionCount,
            r6Point = r6PointCount,
            r6List = r6ListCount,
        )
        logV1.relayStats(stats.toDetailMap())
    }

    internal fun appendLog(line: String) {
        ReleaseLogPolicy.emitLogcat(LOG_TAG, line)
        val ts = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        val shown = ReleaseLogPolicy.redactLine(line)
        synchronized(messagesLock) {
            if (transportLogs.size >= 120) transportLogs.removeFirst()
            transportLogs.addLast("[$ts] $shown")
        }
        notifyUi()
    }

    /**
     * BUGHUNT-2 (BH2-05): collapsed to at most one queued render.
     *
     * This used to call every listener inline, on whatever thread produced the change — the GATT
     * worker on every received frame, the BLE handler on every advert, and `appendLog()` on every log
     * line. `MainActivity.onStateChanged()` then does `runOnUiThread { renderState() }`, so a busy
     * relay turned remote traffic into an unbounded stream of full re-renders on the main thread.
     */
    internal fun notifyUi() {
        if (listeners.isEmpty()) return
        if (!uiNotify.tryBegin()) return
        mainHandler.post {
            uiNotify.end()
            for (l in listeners) {
                l.onStateChanged()
            }
        }
    }

    companion object {
        private const val LOG_TAG = "LinkUpBle"
        private const val AUTO_START_POLL_MS = 1_500L
        private const val EXPIRY_SWEEP_MS = 15_000L
        private const val PAIRING_TICK_MS = 1_000L
        private const val CROWD_REFRESH_MS = 2_000L
        private const val RELAY_STATS_INTERVAL_MS = 60_000L
        private const val WIDGET_RELOAD_MIN_MS = 60_000L

        /** DEVICE-API: app-private directory holding one file per frame waiting for `/device/v1/frames`. */
        private const val REPORT_SYNC_DIR = "report-sync"

        /**
         * DEVICE-API: how often the two GET feeds (`reports/active`, `announcements`) are polled while
         * the app is in the foreground and the user shares reports. Once a minute is enough for a desk
         * that a human is watching, and it keeps the phone's data use invisible.
         */
        private const val REPORT_PULL_INTERVAL_SEC = 60L

        /** Frames[] from the announcement feed are not real peers; the log names the source instead. */
        private const val HTTP_ANNOUNCEMENT_SOURCE = "http-announcements"
        /** BH2-06: cap on the RAM-only verified-announcement history (was unbounded). */
        private const val MAX_DELIVERED_BROADCASTS = 128
        /** BH2-07: at most one dedup rewrite per this window while frames are arriving. */
        private const val SEEN_PERSIST_MIN_INTERVAL_SEC = 2L
        private const val NEARBY_SCOPE = "nearby"
        private const val PREFS_NAME = "linkup_notification_prefs"
        private const val RELAY_POLICY_PREFS_NAME = "linkup_relay_policy"
        private const val LOC_SHARING_PREFS_NAME = "linkup_location_sharing"
        private const val KEY_SHARE_POSITION = "share_position_nearby"
        private const val KEY_SHARE_POSITION_PROMPTED = "share_position_prompted"
        private const val KEY_HIDE_PREVIEW = "hide_preview"
        private const val KEY_MUTED = "muted"
        private const val CHANNEL_TRANSPORT = "linkup_ble_transport"
        private const val CHANNEL_MESSAGES = "linkup_messages"
        private const val CHANNEL_ORGANIZER = "linkup_organizer_alerts"
        private const val NOTIFICATION_ID_FOREGROUND = 1001

        /** Pure, unit-testable FGS type decision (RADAR-3 §3.1). */
        internal fun resolveForegroundServiceTypes(
            sharingEnabled: Boolean,
            fineLocationGranted: Boolean,
            appForeground: Boolean,
        ): Int {
            var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
            if (sharingEnabled && fineLocationGranted && appForeground) {
                types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
            }
            return types
        }
    }
}

/**
 * AUDIT-6: guards late BLE/NET callbacks after `onDestroy()` calls `workerExecutor.shutdownNow()`.
 */
internal fun ExecutorService.executeSafe(task: Runnable): Boolean {
    if (isShutdown || isTerminated) return false
    return try {
        execute(task)
        true
    } catch (_: RejectedExecutionException) {
        false
    }
}

/**
 * AUDIT-5: disables logcat emission and redacts full user_id/display names in release builds.
 */
internal object ReleaseLogPolicy {
    fun emitLogcat(
        tag: String,
        line: String,
        isDebug: Boolean = BuildConfig.DEBUG,
        sink: (String, String) -> Unit = { t, m -> Log.i(t, m) },
    ) {
        if (isDebug) sink(tag, line)
    }

    fun formatServiceInitLog(
        ownUserId: Bytes8,
        displayName: String,
        isDebug: Boolean = BuildConfig.DEBUG,
    ): String =
        if (isDebug) {
            "Service initialized: user_id=${ownUserId.toHex()} ($displayName)"
        } else {
            "Service initialized: user=${ownUserId.shortHex()}"
        }

    /**
     * PRIV-ANDROID-RINGLOG: `appendLog()` keeps the last 120 lines for the in-app log panel, and that
     * ring is separate from logcat. Gating `emitLogcat()` therefore left a release build still holding
     * friends' display names, the pairing SAS and peer ids in memory and on screen. Below debug, keep
     * the shape of the diagnostic (the tag, the counters, the frame type) and drop the identifying
     * parts. Debug builds are untouched: this is a diagnostic tool and it should stay one.
     */
    private val sasPattern = Regex("SAS=\\d+")
    private val declinedPattern = Regex("(Declined pairing with ).*$")
    private val nameBeforeSasPattern = Regex("from .*? \\(SAS=")
    private val ownNamePattern = Regex("((?:Display name updated|Username onboarding complete): ).*$")
    private val longHexPattern = Regex("[0-9a-f]{8,}")

    fun redactLine(line: String, isDebug: Boolean = BuildConfig.DEBUG): String {
        if (isDebug) return line
        var out = sasPattern.replace(line, "SAS=***")
        out = declinedPattern.replace(out, "$1<friend>")
        out = nameBeforeSasPattern.replace(out, "from <friend> (SAS=")
        out = ownNamePattern.replace(out, "$1<name>")
        return longHexPattern.replace(out) { m -> m.value.take(3) + "\u2026" }
    }
}
