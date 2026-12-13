package org.linkup.app.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelUuid
import android.os.SystemClock
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.ChunkCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.IdentityConnectGate
import org.linkup.app.protocol.PairingAckPolicy
import org.linkup.app.protocol.QueuedFrame
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayPolicy
import org.linkup.app.protocol.RelayTransportCounters
import org.linkup.app.signal.AdvertClassifier
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Candidate known peer eligible for an outbound BLE connection (TE-1 §4.5).
 */
data class RankedPeerCandidate(
    val userId: Bytes8,
    val address: String,
    val eligibleCount: Int,
    val hasDirectFrame: Boolean,
    val rssi: Int,
)

enum class ConnectDecision {
    CONNECT_NORMAL,
    CONNECT_EXPLORATION,
    DEFER_TO_RANKED_PASS,
    SKIP,
}

/**
 * Pure, deterministic TE-1 connection controller owned by [LinkUpGattClient]:
 * - Tracks LinkUp neighbour density (distinct LinkUp peers advertising in the last 60 s, pruned at snapshot time).
 * - Applies §4.5 connection ranking (dst first, RSSI floor with exploration slot, last free slot via ranked pass).
 * - Applies §4.6 identity-read throttle when enabled (OFF by default).
 * - Accumulates [RelayTransportCounters] for LOG-v1 `relay_stats`.
 */
class RelayConnectionController(
    initialPolicy: RelayPolicy = RelayPolicy.BASELINE,
) {
    @Volatile
    private var policy: RelayPolicy = initialPolicy

    private val linkUpLastSeenMsByKey = LinkedHashMap<String, Long>()
    private var cachedDensity: Int = 0
    private var lastDensityPublishMs: Long = Long.MIN_VALUE
    private var lastUnknownConnectMs: Long = Long.MIN_VALUE

    private var connects: Int = 0
    private var identityConnects: Int = 0
    private var connectFailures: Int = 0
    private var txFrames: Int = 0

    @Synchronized
    fun relayPolicy(): RelayPolicy = policy

    @Synchronized
    fun setRelayPolicy(newPolicy: RelayPolicy) {
        policy = newPolicy
    }

    /**
     * Records a LinkUp advert from [peerKey] at [nowMs].
     * Returns the updated density when it changes (throttled to at most once every 5 s), else null.
     */
    @Synchronized
    fun recordLinkUpAdvert(peerKey: String, nowMs: Long): Int? {
        linkUpLastSeenMsByKey[peerKey] = nowMs
        if (lastDensityPublishMs != Long.MIN_VALUE &&
            (nowMs - lastDensityPublishMs) < DENSITY_PUBLISH_INTERVAL_MS
        ) {
            return null
        }
        lastDensityPublishMs = nowMs
        val density = pruneAndCountDensityLocked(nowMs)
        if (density == cachedDensity) return null
        cachedDensity = density
        return density
    }

    /**
     * Counts distinct LinkUp peers seen within the last 60 s at [nowMs], pruning stale entries
     * so `relay_stats` stays fresh even when no new advert arrives.
     */
    @Synchronized
    fun currentDensity(nowMs: Long): Int {
        val density = pruneAndCountDensityLocked(nowMs)
        cachedDensity = density
        return density
    }

    /**
     * TE-1 §4.6 identity-read throttle gate (OFF by default).
     * Returns true if an unknown-peer IDENTITY-read connect is allowed at [nowMs], recording the attempt time.
     */
    @Synchronized
    fun tryAcquireIdentityConnect(nowMs: Long): Boolean {
        val density = pruneAndCountDensityLocked(nowMs)
        if (policy.shouldThrottleIdentityConnect(density, lastUnknownConnectMs, nowMs)) {
            return false
        }
        lastUnknownConnectMs = nowMs
        return true
    }

    /**
     * TE-1 §4.5 immediate connect decision when an advert arrives for a known peer with eligible frames.
     * - Baseline (`rankConnections == false`): connects immediately in advert order.
     * - TE-1: dst peer connects at once (ignoring RSSI floor); below-floor peers use the exploration slot;
     *   the last free slot is deferred to the ranked pass.
     */
    @Synchronized
    fun decideImmediateConnect(
        candidate: RankedPeerCandidate,
        activeSessionCount: Int,
        activeExplorationCount: Int,
        maxConnections: Int = BleSpec.MAX_OUTBOUND_CONNECTIONS,
    ): ConnectDecision {
        if (activeSessionCount >= maxConnections) return ConnectDecision.SKIP
        if (!policy.rankConnections) return ConnectDecision.CONNECT_NORMAL
        if (candidate.hasDirectFrame) return ConnectDecision.CONNECT_NORMAL
        if (candidate.rssi < policy.rssiFloorDbm) {
            return if (activeExplorationCount < policy.explorationSlots) {
                ConnectDecision.CONNECT_EXPLORATION
            } else {
                ConnectDecision.SKIP
            }
        }
        if (maxConnections - activeSessionCount <= 1) {
            return ConnectDecision.DEFER_TO_RANKED_PASS
        }
        return ConnectDecision.CONNECT_NORMAL
    }

    /**
     * TE-1 §4.5 ranked pass: fills remaining free slots in order `dst > eligibleCount > RSSI > userId`.
     * Filters out peers below [RelayPolicy.rssiFloorDbm] unless they have a direct (`dst`) frame.
     */
    @Synchronized
    fun selectRankedPassCandidates(
        candidates: List<RankedPeerCandidate>,
        activeAddresses: Set<String>,
        maxConnections: Int = BleSpec.MAX_OUTBOUND_CONNECTIONS,
    ): List<RankedPeerCandidate> {
        if (!policy.rankConnections) return emptyList()
        val slotsLeft = maxConnections - activeAddresses.size
        if (slotsLeft <= 0) return emptyList()
        return candidates
            .filter { !activeAddresses.contains(it.address) && (it.hasDirectFrame || it.rssi >= policy.rssiFloorDbm) }
            .sortedWith(RANKED_COMPARATOR)
            .take(slotsLeft)
    }

    @Synchronized
    fun recordConnectAttempt(readsIdentity: Boolean) {
        connects += 1
        if (readsIdentity) {
            identityConnects += 1
        }
    }

    @Synchronized
    fun recordFrameTx() {
        txFrames += 1
    }

    @Synchronized
    fun recordConnectFailureOutcome() {
        connectFailures += 1
    }

    /** Snapshot of cumulative transport counters with density evaluated from the 60 s window at [nowMs]. */
    @Synchronized
    fun countersSnapshot(nowMs: Long): RelayTransportCounters = RelayTransportCounters(
        connects = connects,
        identityConnects = identityConnects,
        connectFailures = connectFailures,
        txFrames = txFrames,
        density = currentDensity(nowMs),
    )

    @Synchronized
    fun clearTransientState() {
        lastUnknownConnectMs = Long.MIN_VALUE
    }

    private fun pruneAndCountDensityLocked(nowMs: Long): Int {
        val it = linkUpLastSeenMsByKey.entries.iterator()
        while (it.hasNext()) {
            val seenAt = it.next().value
            if (nowMs - seenAt > DENSITY_WINDOW_MS) {
                it.remove()
            }
        }
        return linkUpLastSeenMsByKey.size
    }

    companion object {
        const val DENSITY_WINDOW_MS: Long = 60_000L
        const val DENSITY_PUBLISH_INTERVAL_MS: Long = 5_000L
        const val RANKED_PASS_DELAY_MS: Long = 300L

        val RANKED_COMPARATOR: Comparator<RankedPeerCandidate> = Comparator { a, b ->
            if (a.hasDirectFrame != b.hasDirectFrame) {
                return@Comparator if (a.hasDirectFrame) -1 else 1
            }
            if (a.eligibleCount != b.eligibleCount) {
                return@Comparator b.eligibleCount.compareTo(a.eligibleCount)
            }
            if (a.rssi != b.rssi) {
                return@Comparator b.rssi.compareTo(a.rssi)
            }
            a.userId.toHex().compareTo(b.userId.toHex())
        }
    }
}

/**
 * BLE Central role per BLE-SPEC v1.2 §3.1, §3.2, §3.3, §4, §6.2:
 * - Foreground scanner filtered on SERVICE_LINKUP UUID
 * - Always connects with BluetoothDevice.TRANSPORT_LE
 * - Requests MTU 185, computes W = min(mtu - 3, 512) (Android 14+ MTU 517 safe)
 * - Reads IDENTITY once per unknown/rotated MAC address -> caches by user_id
 * - Writes eligible frames sequentially (.withResponse), marks sent_to ONLY on last chunk ack
 * - Enforces max 4 simultaneous outbound connections and disconnects immediately after drain
 */
class LinkUpGattClient(
    private val context: Context,
    private val bluetoothManager: BluetoothManager,
    private val relayEngine: RelayEngine,
    private val peerRegistry: PeerSessionRegistry,
    private val onPeerUpdated: () -> Unit,
    private val onAmbientBleSeen: (address: String, rssi: Int) -> Unit = { _, _ -> },
    private val onFrameHandedOver: ((org.linkup.app.protocol.LinkUpFrame) -> Unit)? = null,
    private val logV1: LogV1Logger? = null,
    /**
     * PAIR-ACK (`513d0bd2`): the shared urgent-delivery policy. `null` keeps the pre-fix behaviour (plain
     * unknown-peer backoff + identity throttle), so tests can construct a client without one.
     */
    private val pairingAckPolicy: PairingAckPolicy? = null,
    private val onLog: (String) -> Unit,
    relayPolicy: RelayPolicy = RelayPolicy.BASELINE,
    private val onLinkUpDensityChanged: ((Int) -> Unit)? = null,
) {
    private val handlerThread = HandlerThread("LinkUpBleClient").apply { start() }
    private val handler = Handler(handlerThread.looper)

    private var scanner: BluetoothLeScanner? = null
    @Volatile
    var isScanning: Boolean = false
        private set

    private val activeSessions = ConcurrentHashMap<String, OutboundSession>()
    private val retryPolicy = OutboundRetryPolicy()
    private val connectionController = RelayConnectionController(relayPolicy)
    private val overflowProbeLimiter = IosOverflowProbeLimiter()
    private val lastPeerSeenLogMs = HashMap<Bytes8, Long>()
    private val frameSeqCounter = AtomicInteger(0)

    private var rankedPassScheduled: Boolean = false

    // BUGHUNT-2 (BH2-04): scan start bookkeeping. `lastScanStartMs` is an elapsed-realtime stamp so a
    // wall-clock jump cannot fake a restart interval; `scanFailureStreak` drives the recovery backoff.
    private var lastScanStartMs: Long? = null
    private var scanRecoveryScheduled: Boolean = false
    // BH2-04 (re-review 8490): the streak and the "this scan proved it works" flag live in one tested object,
    // because the bug was a one-line wiring mistake here that no harness could see. A successful startScan()
    // call is NOT evidence — the failure arrives asynchronously — so only a result (or a scan that ran long
    // enough) resets the streak.
    private val scanFailures = ScanFailureStreak()

    // BUGHUNT-2 (BH2-04 review): generation + desired-state guard, so a late `onScanFailed` from a scan we
    // already stopped cannot resurrect the scan after an explicit stop or service shutdown.
    private val scanDesired = ScanDesiredStateGuard()
    private var scanRecoveryGeneration: Long = 0L

    private val scanRecoveryRunnable = Runnable {
        scanRecoveryScheduled = false
        // One predicate, shared with the unit test: desired state + generation + not already scanning +
        // permissions. A callback alone can never make this true.
        if (!scanDesired.mayRunRecovery(
                scheduledGeneration = scanRecoveryGeneration,
                isScanning = isScanning,
                hasPermissions = BlePermissions.hasScan(context) && BlePermissions.hasConnect(context),
            )
        ) {
            onLog(
                "BLE scan recovery skipped (desired=${scanDesired.isDesiredRunning()} " +
                    "generation=$scanRecoveryGeneration/${scanDesired.currentGeneration()} scanning=$isScanning)"
            )
            return@Runnable
        }
        // A failed attempt re-enters onScanFailed, which re-arms the (longer) backoff. Deliberately the
        // recovery entry point: a recovery start is not an explicit start, so it must not reset the streak.
        onLog("BLE scan recovery attempt (streak=${scanFailures.current})")
        startScanningInternal(isRecovery = true)
    }

    /**
     * BH2-04: after `onScanFailed` nothing ever restarted the scan (silent dead relay).
     *
     * Re-review 8490: the streak is derived from what the failed scan proved
     * ([ScanRestartPolicy.nextFailureStreak]) instead of being incremented blindly, because a start that
     * "succeeds" and then fails asynchronously must still count towards the cap.
     */
    private fun scheduleScanRecovery(errorCode: Int, ranForMs: Long? = null) {
        if (scanRecoveryScheduled) return
        val streak = scanFailures.noteFailure(ranForMs)
        if (!scanFailures.shouldKeepRetrying()) {
            onLog(
                "BLE scan recovery giving up after $streak consecutive failures " +
                    "(errorCode=$errorCode); the next explicit start re-arms it"
            )
            return
        }
        scanRecoveryScheduled = true
        // Capture the generation this recovery belongs to: any later start/stop makes it stale.
        scanRecoveryGeneration = scanDesired.currentGeneration()
        val delayMs = ScanRestartPolicy.failureBackoffMs(streak)
        onLog("BLE scan recovery in ${delayMs}ms (errorCode=$errorCode, streak=$streak)")
        handler.postDelayed(scanRecoveryRunnable, delayMs)
    }
    /**
     * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): the radio came back.
     *
     * A radio that is off is a state, not a failure, so this is driven by `ACTION_STATE_CHANGED` rather than by
     * inventing a scan failure. Bounded by the ruling: never on missing permissions, and never past the
     * [ScanRestartPolicy.MAX_RECOVERY_ATTEMPTS] cap, so a flapping adapter cannot spin.
     *
     * @return true when a recovery attempt was armed.
     */
    fun onAdapterTurnedOn(): Boolean {
        val hasPermissions = BlePermissions.hasScan(context) && BlePermissions.hasConnect(context)
        if (!scanDesired.mayRunAdapterRecovery(isScanning, hasPermissions, scanFailures.current)) {
            onLog(
                "BLE adapter-on recovery skipped (desired=${scanDesired.isDesiredRunning()} " +
                    "permissions=$hasPermissions scanning=$isScanning streak=${scanFailures.current})"
            )
            return false
        }
        return armImmediateRecovery("adapter_on")
    }

    /**
     * ANDROID-SCAN-RECOVERY-TRIGGERS (cde45233): the radio went away.
     *
     * Arms exactly one attempt (the runnable will find the adapter off and do nothing, which is why this costs
     * nothing) so the client is in a coherent "waiting for the radio" state instead of believing a scan is
     * running that Android has already killed. Not counted against the streak: this is not a failure.
     *
     * @return true when a recovery attempt was armed.
     */
    fun onAdapterTurnedOff(): Boolean {
        if (!scanDesired.isDesiredRunning()) return false
        isScanning = false
        return armImmediateRecovery("adapter_off")
    }

    /**
     * Arms the existing recovery runnable with no delay, so an external trigger gets the same generation and
     * desired-state checks a delayed attempt gets (a stop that lands in between still cancels it).
     */
    private fun armImmediateRecovery(source: String): Boolean {
        if (scanRecoveryScheduled) return false // one armed attempt at a time: a flapping adapter cannot spin
        scanRecoveryScheduled = true
        scanRecoveryGeneration = scanDesired.currentGeneration()
        onLog("BLE scan recovery armed immediately ($source)")
        handler.post(scanRecoveryRunnable)
        return true
    }

    private val rankedPassRunnable = Runnable {
        rankedPassScheduled = false
        runRankedPass()
    }

    private var retryDrainScheduledAtMs: Long = Long.MAX_VALUE
    private val retryDrainRunnable = Runnable {
        retryDrainScheduledAtMs = Long.MAX_VALUE
        attemptDrainKnownPeers()
    }

    fun setRelayPolicy(policy: RelayPolicy) {
        connectionController.setRelayPolicy(policy)
    }

    fun relayTransportCountersSnapshot(nowMs: Long = System.currentTimeMillis()): RelayTransportCounters =
        connectionController.countersSnapshot(nowMs)

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handleScanResult(result)
        }

        override fun onBatchScanResults(results: MutableList<ScanResult>) {
            for (r in results) handleScanResult(r)
        }

        override fun onScanFailed(errorCode: Int) {
            isScanning = false
            val ranForMs = lastScanStartMs?.let { SystemClock.elapsedRealtime() - it }
            onLog("BLE scan FAILED errorCode=$errorCode")
            // BUGHUNT-2 (BH2-04): without this the transport stayed silently dead for the rest of the
            // service lifetime (UI still showed "connected") after any scan failure, including the
            // SCAN_FAILED_SCANNING_TOO_FREQUENTLY that our own restart storm provoked.
            scheduleScanRecovery(errorCode, ranForMs = ranForMs)
        }
    }

    /**
     * Secondary passive foreground scanner (empty ScanFilter list, TEST_MATRIX F3-03)
     * counting nearby non-LinkUp BLE devices (watches, earbuds, bystander phones) into HyperLogLog.
     * Never opens GATT connections to non-LinkUp devices.
     */
    private val ambientScanCallback = object : ScanCallback() {
        private fun handleAmbient(result: ScanResult) {
            val addr = result.device?.address ?: return
            val record = result.scanRecord
            if (record != null) {
                val applePayload = record.getManufacturerSpecificData(AdvertClassifier.APPLE_COMPANY_ID)
                val svcUuids = record.serviceUuids?.map { it.uuid } ?: emptyList()
                val svcDataUuids = record.serviceData?.keys?.map { it.uuid } ?: emptyList()
                if (AdvertClassifier.isInfrastructureBeacon(applePayload, svcUuids, svcDataUuids)) {
                    return
                }
            }
            onAmbientBleSeen(addr, result.rssi)
        }

        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handleAmbient(result)
        }

        override fun onBatchScanResults(results: MutableList<ScanResult>) {
            for (r in results) {
                handleAmbient(r)
            }
        }

        override fun onScanFailed(errorCode: Int) {
            onLog("Passive ambient HLL scan unavailable errorCode=$errorCode (LinkUp scan unaffected)")
        }
    }
    @Volatile
    private var isAmbientScanning: Boolean = false

    /**
     * Explicit start (user Start, service start, adapter returned). Deliberately resets the failure streak: a
     * deliberate start is a fresh chance, which is the honest escape hatch once the recovery cap is reached.
     * The internal recovery path does not get that reset — see [startScanningInternal].
     */
    @SuppressLint("MissingPermission")
    fun startScanning(): Boolean = startScanningInternal(isRecovery = false)

    @SuppressLint("MissingPermission")
    private fun startScanningInternal(isRecovery: Boolean): Boolean {
        // BH2-04: an explicit start is a new desired generation; every recovery runnable armed before this
        // point is stale and must not act (it belongs to a scan the caller has already replaced).
        scanDesired.noteStartRequested()
        // BH2-04 (re-review 8490): only an explicit start clears the streak; a recovery start must keep it,
        // otherwise a radio that fails asynchronously retries at the base delay forever (ScanFailureStreak).
        scanFailures.noteStartRequested(isRecovery = isRecovery)
        val adapter = bluetoothManager.adapter ?: run {
            onLog("BLE scan failed: no BluetoothAdapter")
            return false
        }
        if (!adapter.isEnabled) {
            onLog("BLE scan failed: Bluetooth disabled")
            return false
        }
        if (!BlePermissions.hasScan(context) || !BlePermissions.hasConnect(context)) {
            onLog("BLE scan failed: missing BLUETOOTH_SCAN/CONNECT permission")
            return false
        }

        stopScanningInternal()

        val leScanner = adapter.bluetoothLeScanner ?: run {
            onLog("BLE scanner unavailable")
            return false
        }
        scanner = leScanner

        // §3.1: Foreground scan filtering on LINKUP 128-bit service UUID.
        val filter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(BleSpec.SERVICE_LINKUP))
            .build()
        // cefc2ff4: backgrounded/locked iPhones move the service UUID into Apple's overflow area.
        // Match the overflow advert too; the GATT discovery below is still the proof (the bit is
        // a broad hint, and until LINKUP_BIT is measured the filter matches any overflow advert).
        val overflow = IosOverflowArea.scanFilter()
        val overflowFilter = ScanFilter.Builder()
            .setManufacturerData(IosOverflowArea.APPLE_COMPANY_ID, overflow.data, overflow.mask)
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()

        // BUGHUNT-2 (BH2-02): BLUETOOTH_SCAN can be revoked or the adapter switched off between the
        // checks above and this call; the throw would land on the BLE handler thread with no catch.
        val startFailure = BleOpGuard.guard {
            leScanner.startScan(listOf(filter, overflowFilter), settings, scanCallback)
        }
        if (startFailure != null) {
            isScanning = false
            onLog("BLE scanning start failed ($startFailure)")
            if (startFailure == BleOpGuard.REASON_ADAPTER_OFF) {
                // The adapter came back later: give the service a chance to recreate the scan.
                scheduleScanRecovery(SCAN_ERROR_START_FAILED, ranForMs = null)
            }
            return false
        }
        isScanning = true
        lastScanStartMs = SystemClock.elapsedRealtime()
        logV1?.scanStart()
        onLog("BLE scanning started (ScanFilter SERVICE_LINKUP + iOS overflow)")

        // Start passive unfiltered HLL crowd scan (TEST_MATRIX F3-03) without impacting LinkUp scan
        try {
            val ambientSettings = ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_POWER)
                .build()
            leScanner.startScan(emptyList(), ambientSettings, ambientScanCallback)
            isAmbientScanning = true
            onLog("Passive ambient BLE HLL scan started (non-LinkUp crowd sensing active)")
        } catch (e: Exception) {
            isAmbientScanning = false
            onLog("Passive ambient HLL scan skipped: ${e.message}")
        }
        return true
    }

    @SuppressLint("MissingPermission")
    fun stopScanning() {
        // BH2-04: an explicit stop bumps the desired generation, so a late `onScanFailed` (or a recovery
        // runnable already queued) can no longer tell us to scan again.
        scanDesired.noteStopRequested()
        stopScanningInternal()
    }

    /**
     * BH2-04: the actual teardown, shared by [startScanning] (which re-arms a fresh scan right after) and
     * [stopScanning]. Deliberately does NOT touch [scanDesired]: `startScanning` calls it *after* bumping the
     * start generation, and the desired state there is "running", not "stopped".
     */
    @SuppressLint("MissingPermission")
    private fun stopScanningInternal() {
        isScanning = false
        // BH2-04: a queued recovery must never outlive an explicit stop (user tapped Stop, or the
        // service is being destroyed).
        scanRecoveryScheduled = false
        handler.removeCallbacks(scanRecoveryRunnable)
        val wasAmbient = isAmbientScanning
        isAmbientScanning = false
        try {
            if (BlePermissions.hasScan(context)) {
                scanner?.stopScan(scanCallback)
                if (wasAmbient) {
                    scanner?.stopScan(ambientScanCallback)
                }
            }
        } catch (_: SecurityException) {
        }
        scanner = null

        handler.post {
            handler.removeCallbacks(retryDrainRunnable)
            handler.removeCallbacks(rankedPassRunnable)
            rankedPassScheduled = false
            retryDrainScheduledAtMs = Long.MAX_VALUE
            for (session in activeSessions.values.toList()) {
                session.closeNow("client_stopped")
            }
            activeSessions.clear()
            retryPolicy.clearAll()
            connectionController.clearTransientState()
        }
    }

    fun shutdown() {
        stopScanning()
        handlerThread.quitSafely()
    }

    /**
     * Triggered when a new frame is originated/relayed so known nearby peers get connected promptly.
     * Respects failure backoff (`failedAddressUntilMs`) and drops stale rotated RPA MACs (> 60 s).
     */
    fun nudgeKnownPeers() {
        peerRegistry.onNewFrameQueued()
        handler.post {
            attemptDrainKnownPeers()
        }
    }

    /**
     * PAIR-ACK (`513d0bd2`, iOS `requestUrgentDelivery`): called right after a one-shot pairing frame is
     * queued for [peerUserId]. Opens the urgent window on the shared [PairingAckPolicy] and starts delivery
     * now instead of waiting for an idle scan: a known peer is nudged immediately; a peer we have never
     * `IDENTITY`-read gets a fresh scan so its next advert becomes an identity connect, with the
     * unknown-peer backoff and identity throttle relaxed to 1 s while the window is open.
     *
     * [ackMsgIdHex] is the `FRIEND_ACK` `msg_id` when the caller wants the `pairing_ack_tx_path` line on
     * delivery; pass `null` for the RECEIPT after `FRIEND_CONFIRM`, which only needs the window.
     *
     * Local policy only, no wire change: `SPEC.md §3.3` still caps 4 simultaneous outbound connections, and
     * an immediate reconnect is allowed because a new frame became eligible for that peer.
     */
    fun requestUrgentPairingDelivery(
        peerUserId: Bytes8,
        ackMsgIdHex: String? = null,
    ): PairingAckPolicy.DeliveryContext {
        val context = pairingDeliveryContext(peerUserId)
        val policy = pairingAckPolicy
        if (policy != null) {
            val peerHex = peerUserId.toHex()
            if (ackMsgIdHex != null) {
                policy.noteAckQueued(peerHex, ackMsgIdHex, context.hasIdentifiedLink)
            } else {
                policy.startWindow(peerHex)
            }
        }
        peerRegistry.onNewFrameQueued()
        handler.post {
            if (context.hasIdentifiedLink) {
                attemptDrainKnownPeers()
            } else {
                restartScanForUrgentDelivery()
            }
        }
        return context
    }

    /** PAIR-ACK: the transport facts logged on `pairing_ack_queued` (counters/flags only, never coordinates). */
    fun pairingDeliveryContext(peerUserId: Bytes8): PairingAckPolicy.DeliveryContext =
        PairingAckPolicy.DeliveryContext(
            hasIdentifiedLink = hasIdentifiedPeripheral(peerUserId),
            isTransportRunning = isScanning,
            // There is no low-duty background scan mode on Android: this central only scans at
            // SCAN_MODE_LOW_LATENCY while the foreground service runs, so the flag is always false here.
            isBackgroundScanMode = false,
            activeSessions = activeSessions.size,
        )

    private fun hasIdentifiedPeripheral(peerUserId: Bytes8): Boolean =
        activeSessions.values.any { it.peerUserId == peerUserId } ||
            peerRegistry.snapshots().any { it.userId == peerUserId }

    /**
     * Stop + restart the filtered scan so the peer's advert is reported again right away.
     *
     * BUGHUNT-2 (BH2-04): this path runs once per accepted `FRIEND_REQ`, and any stranger can send
     * `FRIEND_REQ`. A stop+start pair per frame is a restart storm (radio churn, battery, and the OS
     * scan-frequency quota that then kills the scan we were trying to refresh), so restarts are
     * coalesced with [ScanRestartPolicy]: at most one per [ScanRestartPolicy.MIN_RESTART_INTERVAL_MS].
     * A suppressed restart only delays the ACK by that interval — the advert stream is continuous.
     */
    @SuppressLint("MissingPermission")
    private fun restartScanForUrgentDelivery() {
        if (!isScanning) return
        if (!BlePermissions.hasScan(context)) return
        val nowMs = SystemClock.elapsedRealtime()
        if (!ScanRestartPolicy.mayRestartNow(nowMs, lastScanStartMs)) {
            onLog("Urgent scan restart coalesced (min interval ${ScanRestartPolicy.MIN_RESTART_INTERVAL_MS}ms)")
            return
        }
        startScanning()
    }

    @SuppressLint("MissingPermission")
    private fun attemptDrainKnownPeers() {
        val adapter = bluetoothManager.adapter ?: return
        if (!adapter.isEnabled || !BlePermissions.hasConnect(context)) return
        val now = System.currentTimeMillis()
        val snapshots = peerRegistry.snapshots()
        if (connectionController.relayPolicy().rankConnections) {
            runRankedPassWithSnapshots(adapter, snapshots, now)
        } else {
            val candidates = retryPolicy.selectNudgeCandidates(
                peers = snapshots,
                activeAddresses = activeSessions.keys,
                hasEligibleFrames = { relayEngine.hasEligibleFramesFor(it) },
                canConnectForTransfer = { uid, hasWork -> peerRegistry.canConnectForTransfer(uid, hasWork) },
                maxConnections = BleSpec.MAX_OUTBOUND_CONNECTIONS,
                nowMs = now,
            )
            for (peer in candidates) {
                if (activeSessions.size >= BleSpec.MAX_OUTBOUND_CONNECTIONS) break
                try {
                    val device = adapter.getRemoteDevice(peer.latestAddress)
                    startOutboundSession(device, peer.lastRssi, peer.userId)
                } catch (_: IllegalArgumentException) {
                }
            }
        }
        // If any non-stale, non-blocked peer with eligible frames is currently backed off, ensure a retry timer is armed.
        val nextDelay = retryPolicy.nextRetryDelayMs(
            peers = snapshots,
            activeAddresses = activeSessions.keys,
            hasEligibleFrames = { relayEngine.hasEligibleFramesFor(it) },
            isBlocked = { peerRegistry.isBlocked(it) },
            nowMs = System.currentTimeMillis(),
        )
        if (nextDelay != null) {
            scheduleRetryDrain(nextDelay)
        }
    }

    private fun scheduleRankedPass() {
        if (!connectionController.relayPolicy().rankConnections || rankedPassScheduled) return
        rankedPassScheduled = true
        handler.postDelayed(rankedPassRunnable, RelayConnectionController.RANKED_PASS_DELAY_MS)
    }

    @SuppressLint("MissingPermission")
    private fun runRankedPass() {
        val adapter = bluetoothManager.adapter ?: return
        if (!adapter.isEnabled || !BlePermissions.hasConnect(context)) return
        runRankedPassWithSnapshots(adapter, peerRegistry.snapshots(), System.currentTimeMillis())
    }

    @SuppressLint("MissingPermission")
    private fun runRankedPassWithSnapshots(
        adapter: android.bluetooth.BluetoothAdapter,
        snapshots: List<PeerSnapshot>,
        nowMs: Long,
    ) {
        if (!connectionController.relayPolicy().rankConnections) return
        val rankedInputs = ArrayList<RankedPeerCandidate>()
        for (peer in snapshots) {
            if (activeSessions.containsKey(peer.latestAddress)) continue
            if (retryPolicy.isAddressStale(peer.lastSeenMs, nowMs)) continue
            if (retryPolicy.isAddressBackedOff(peer.latestAddress, nowMs)) continue
            val eligible = relayEngine.eligibleFramesFor(peer.userId)
            if (eligible.isEmpty()) continue
            if (!peerRegistry.canConnectForTransfer(peer.userId, true)) continue
            rankedInputs.add(
                RankedPeerCandidate(
                    userId = peer.userId,
                    address = peer.latestAddress,
                    eligibleCount = eligible.size,
                    hasDirectFrame = eligible.any { it.frame.dstId == peer.userId },
                    rssi = peer.lastRssi,
                )
            )
        }
        val selected = connectionController.selectRankedPassCandidates(
            candidates = rankedInputs,
            activeAddresses = activeSessions.keys,
            maxConnections = BleSpec.MAX_OUTBOUND_CONNECTIONS,
        )
        for (candidate in selected) {
            if (activeSessions.size >= BleSpec.MAX_OUTBOUND_CONNECTIONS) break
            try {
                val device = adapter.getRemoteDevice(candidate.address)
                startOutboundSession(device, candidate.rssi, candidate.userId, isExploration = false)
            } catch (_: IllegalArgumentException) {
            }
        }
    }

    private fun scheduleRetryDrain(delayMs: Long) {
        val clampedDelay = delayMs.coerceAtLeast(100L)
        val targetAt = System.currentTimeMillis() + clampedDelay
        if (targetAt < retryDrainScheduledAtMs) {
            handler.removeCallbacks(retryDrainRunnable)
            retryDrainScheduledAtMs = targetAt
            handler.postDelayed(retryDrainRunnable, clampedDelay)
        }
    }

    /**
     * cefc2ff4: true when this result matched Apple's overflow area rather than the primary
     * SERVICE_LINKUP advert. It is only a hint: [IosOverflowArea.LINKUP_BIT] is null until
     * measured, so the GATT discovery in [OutboundSession] still has to find SERVICE_LINKUP.
     */
    private fun isOverflowCandidate(result: ScanResult): Boolean {
        val record = result.scanRecord ?: return false
        val serviceUuids = record.serviceUuids?.map { it.uuid } ?: emptyList()
        val payload = record.getManufacturerSpecificData(IosOverflowArea.APPLE_COMPANY_ID)
        return ScanCandidateGate.classify(serviceUuids, payload) == ScanCandidateKind.IOS_OVERFLOW
    }

    private fun handleScanResult(result: ScanResult) {
        // BH2-04 (re-review 8490): a result is the only unambiguous proof that this scan works, so it is what
        // resets the consecutive-failure streak — not the start call that preceded it.
        scanFailures.noteResult()
        val device = result.device ?: return
        val addr = device.address ?: return
        val rssi = result.rssi
        val overflowCandidate = isOverflowCandidate(result)
        onAmbientBleSeen(addr, rssi)

        handler.post {
            val now = System.currentTimeMillis()
            val cachedUserId = peerRegistry.onScanSeen(addr, rssi)
            if (!overflowCandidate) {
                val densityKey = cachedUserId?.toHex() ?: addr
                connectionController.recordLinkUpAdvert(densityKey, now)?.let { density ->
                    relayEngine.setLocalDensity(density)
                    onLinkUpDensityChanged?.invoke(density)
                }
            }
            if (activeSessions.containsKey(addr)) return@post
            if (activeSessions.size >= BleSpec.MAX_OUTBOUND_CONNECTIONS) return@post

            if (cachedUserId == null) {
                // PAIR-ACK (task 513d0bd2, no wire change): while a pairing frame (FRIEND_ACK/RECEIPT) is
                // urgent, the 3/6/12 s unknown-peer backoff and the TE-1 identity throttle are replaced by
                // the 1 s urgent gate, so the initiator's next advert becomes an identity connect that
                // drains the queued frame. Otherwise the ordinary gates apply unchanged. The 4-connection
                // cap above and the overflow limiter below stay in force in both cases.
                val urgentPairing = pairingAckPolicy?.shouldBypassUnknownPeerGate() == true
                val gate = IdentityConnectGate.decide(
                    urgentPairing = urgentPairing,
                    isAddressBackedOff = retryPolicy.isAddressBackedOff(addr, now),
                    acquireUrgent = { pairingAckPolicy?.tryAcquireUrgentIdentityConnect(addr) == true },
                    acquireIdentityThrottle = { connectionController.tryAcquireIdentityConnect(now) },
                )
                if (gate != IdentityConnectGate.Outcome.CONNECT) return@post
                if (overflowCandidate) {
                    val activeOverflowCount = activeSessions.values.count { it.overflowCandidate }
                    if (!overflowProbeLimiter.tryAcquire(SystemClock.elapsedRealtime(), activeOverflowCount)) {
                        return@post
                    }
                }
                // Unknown MAC (new peer or RPA rotation): connect once to read IDENTITY + drain if eligible.
                startOutboundSession(device, rssi, knownUserId = null, overflowCandidate = overflowCandidate)
            } else {
                val prevLog = lastPeerSeenLogMs[cachedUserId] ?: 0L
                if (now - prevLog >= 2_000L) {
                    lastPeerSeenLogMs[cachedUserId] = now
                    logV1?.peerSeen(cachedUserId, rssi)
                }
                onPeerUpdated()
                if (retryPolicy.isAddressBackedOff(addr, now)) return@post
                val eligible = relayEngine.eligibleFramesFor(cachedUserId)
                val hasWork = eligible.isNotEmpty()
                if (peerRegistry.canConnectForTransfer(cachedUserId, hasWork)) {
                    val candidate = RankedPeerCandidate(
                        userId = cachedUserId,
                        address = addr,
                        eligibleCount = eligible.size,
                        hasDirectFrame = eligible.any { it.frame.dstId == cachedUserId },
                        rssi = rssi,
                    )
                    val activeExploration = activeSessions.values.count { it.isExploration }
                    when (
                        connectionController.decideImmediateConnect(
                            candidate = candidate,
                            activeSessionCount = activeSessions.size,
                            activeExplorationCount = activeExploration,
                            maxConnections = BleSpec.MAX_OUTBOUND_CONNECTIONS,
                        )
                    ) {
                        ConnectDecision.CONNECT_NORMAL ->
                            startOutboundSession(device, rssi, knownUserId = cachedUserId, isExploration = false)
                        ConnectDecision.CONNECT_EXPLORATION ->
                            startOutboundSession(device, rssi, knownUserId = cachedUserId, isExploration = true)
                        ConnectDecision.DEFER_TO_RANKED_PASS ->
                            scheduleRankedPass()
                        ConnectDecision.SKIP -> Unit
                    }
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun startOutboundSession(
        device: BluetoothDevice,
        rssi: Int,
        knownUserId: Bytes8?,
        overflowCandidate: Boolean = false,
        isExploration: Boolean = false,
    ) {
        if (!BlePermissions.hasConnect(context)) return
        val addr = device.address
        if (activeSessions.size >= BleSpec.MAX_OUTBOUND_CONNECTIONS) return
        if (activeSessions.containsKey(addr)) return

        val session = OutboundSession(
            device = device,
            initialRssi = rssi,
            peerUserId = knownUserId,
            overflowCandidate = overflowCandidate,
            isExploration = isExploration,
        )
        activeSessions[addr] = session
        connectionController.recordConnectAttempt(readsIdentity = session.readsIdentity)
        session.connect()
    }

    private inner class OutboundSession(
        val device: BluetoothDevice,
        val initialRssi: Int,
        var peerUserId: Bytes8?,
        val overflowCandidate: Boolean = false,
        val isExploration: Boolean = false,
    ) {
        val startedAtMs: Long = System.currentTimeMillis()
        val readsIdentity: Boolean = peerUserId == null
        var framesTx: Int = 0
            private set

        private var gatt: BluetoothGatt? = null
        private var identityChar: BluetoothGattCharacteristic? = null
        private var inboxChar: BluetoothGattCharacteristic? = null
        private var usableWriteSize: Int = BleSpec.usableWriteSize(BleSpec.MIN_MTU)
        private var mtuDone: Boolean = false
        private var closed: Boolean = false

        private var currentFrame: QueuedFrame? = null
        private var currentChunks: List<ByteArray> = emptyList()
        private var currentChunkIdx: Int = 0

        fun purpose(): String = when {
            readsIdentity -> if (framesTx > 0) "identity+data" else "identity"
            else -> "data"
        }

        fun hasPartialFrame(): Boolean = currentFrame != null && currentChunkIdx > 0

        private val sessionTimeoutRunnable = Runnable {
            onLog("TX timeout on ${device.address} (peer=${peerUserId?.shortHex() ?: "?"})")
            recordConnectFailure()
            closeNow("timeout")
        }

        private val mtuFallbackRunnable = Runnable {
            if (!mtuDone && !closed) {
                mtuDone = true
                usableWriteSize = BleSpec.usableWriteSize(BleSpec.MIN_MTU)
                logV1?.gattConnect(peerUserId, BleSpec.MIN_MTU, usableWriteSize)
                discoverServices()
            }
        }

        private val gattCallback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                handler.post {
                    if (closed) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        onLog("TX GATT status=$status on ${device.address} (state=$newState)")
                        recordConnectFailure()
                        closeNow("gatt_error_$status")
                        return@post
                    }
                    when (newState) {
                        BluetoothProfile.STATE_CONNECTED -> {
                            requestMtu(g)
                        }
                        BluetoothProfile.STATE_DISCONNECTED -> {
                            closeNow("disconnected")
                        }
                    }
                }
            }

            override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
                handler.post {
                    if (closed || mtuDone) return@post
                    mtuDone = true
                    handler.removeCallbacks(mtuFallbackRunnable)
                    val effectiveMtu = if (status == BluetoothGatt.GATT_SUCCESS) mtu else BleSpec.MIN_MTU
                    usableWriteSize = BleSpec.usableWriteSize(effectiveMtu)
                    logV1?.gattConnect(peerUserId, effectiveMtu, usableWriteSize)
                    discoverServices()
                }
            }

            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                handler.post {
                    if (closed) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        recordConnectFailure()
                        closeNow("discover_failed_$status")
                        return@post
                    }
                    val svc = g.getService(BleSpec.SERVICE_LINKUP)
                    identityChar = svc?.getCharacteristic(BleSpec.CHAR_IDENTITY)
                    inboxChar = svc?.getCharacteristic(BleSpec.CHAR_INBOX)
                    if (identityChar == null || inboxChar == null) {
                        if (overflowCandidate) {
                            // A broad overflow match (another Apple app, or the bit is unmeasured):
                            // do not spend a GATT slot on this address again for 10 minutes.
                            recordOverflowMiss()
                        } else {
                            recordConnectFailure()
                        }
                        closeNow("missing_linkup_chars")
                        return@post
                    }
                    if (peerUserId == null) {
                        readIdentity()
                    } else {
                        drainNextFrame()
                    }
                }
            }

            // Android 13+ (API 33+)
            override fun onCharacteristicRead(
                g: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                value: ByteArray,
                status: Int,
            ) {
                handler.post { handleIdentityRead(status, value) }
            }

            // Legacy Android 8..12 (API 26..32)
            @Suppress("DEPRECATION")
            @Deprecated("Deprecated in API 33")
            override fun onCharacteristicRead(
                g: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    val value = characteristic.value ?: ByteArray(0)
                    handler.post { handleIdentityRead(status, value) }
                }
            }

            override fun onCharacteristicWrite(
                g: BluetoothGatt,
                characteristic: BluetoothGattCharacteristic,
                status: Int,
            ) {
                handler.post {
                    if (closed) return@post
                    val frame = currentFrame
                    val peer = peerUserId
                    if (status != BluetoothGatt.GATT_SUCCESS || frame == null || peer == null) {
                        onLog("TX chunk write failed status=$status peer=${peer?.shortHex()}")
                        recordConnectFailure()
                        closeNow("write_failed_$status")
                        return@post
                    }
                    if (currentChunkIdx == currentChunks.lastIndex) {
                        // §6.2: Add P to sent_to ONLY when write response for LAST chunk arrives.
                        framesTx += 1
                        connectionController.recordFrameTx()
                        retryPolicy.recordSuccess(peer, device.address)
                        relayEngine.markSentTo(frame.msgId, peer)
                        onFrameHandedOver?.invoke(frame.frame)
                        logV1?.txDone(frame.frame, peer, extra = relayEngine.txDoneDetail(frame.msgId))
                        // PAIR-ACK: the FRIEND_ACK left the phone (last chunk acked, sent_to updated), so the
                        // delivery path is now known: log pairing_ack_tx_path with queue -> write latency.
                        if (frame.frame.type == FrameType.FRIEND_ACK) {
                            pairingAckPolicy?.noteDelivered(peer.toHex(), frame.msgId.toHex())?.let { d ->
                                logV1?.pairingAckTxPath(
                                    frame = frame.frame,
                                    peerId = peer,
                                    path = d.path,
                                    hadIdentifiedLink = d.hadIdentifiedLink,
                                    msSinceReq = d.msSinceReq,
                                )
                            }
                        }
                        onLog("TX sent ${frame.frame.type} msg=${frame.msgId.shortHex()} -> ${peer.shortHex()} (${currentChunks.size} chunks, W=$usableWriteSize)")
                        currentFrame = null
                        currentChunks = emptyList()
                        currentChunkIdx = 0
                        drainNextFrame()
                    } else {
                        currentChunkIdx += 1
                        writeCurrentChunk()
                    }
                }
            }
        }

        @SuppressLint("MissingPermission")
        fun connect() {
            handler.postDelayed(sessionTimeoutRunnable, 15_000L)
            // §3.3: Android MUST pass BluetoothDevice.TRANSPORT_LE (prevents GATT 133 vs iOS).
            // BUGHUNT-2 (BH2-02): connectGatt throws SecurityException when BLUETOOTH_CONNECT was
            // revoked after startOutboundSession() checked it, and IllegalStateException when the
            // adapter went off in between. Both used to escape into the BLE handler thread.
            val failure = BleOpGuard.guard {
                gatt = device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
            }
            if (failure != null) {
                onLog("TX connectGatt failed ($failure) on ${device.address}")
                recordConnectFailure()
                closeNow(failure)
                return
            }
            if (gatt == null) {
                recordConnectFailure()
                closeNow("connect_null")
            }
        }

        @SuppressLint("MissingPermission")
        private fun requestMtu(g: BluetoothGatt) {
            handler.postDelayed(mtuFallbackRunnable, 2_500L)
            var ok = false
            val failure = BleOpGuard.guard { ok = g.requestMtu(BleSpec.REQUESTED_MTU) }
            if (failure != null) {
                onLog("TX requestMtu failed ($failure) on ${device.address}")
                recordConnectFailure()
                closeNow(failure)
                return
            }
            if (!ok) {
                mtuDone = true
                handler.removeCallbacks(mtuFallbackRunnable)
                usableWriteSize = BleSpec.usableWriteSize(BleSpec.MIN_MTU)
                discoverServices()
            }
        }

        @SuppressLint("MissingPermission")
        private fun discoverServices() {
            var ok = false
            val failure = BleOpGuard.guard { ok = gatt?.discoverServices() ?: false }
            if (failure != null) {
                onLog("TX discoverServices failed ($failure) on ${device.address}")
                recordConnectFailure()
                closeNow(failure)
                return
            }
            if (!ok) {
                recordConnectFailure()
                closeNow("discover_start_failed")
            }
        }

        @SuppressLint("MissingPermission")
        private fun readIdentity() {
            val ch = identityChar ?: return closeNow("no_identity_char")
            var ok = false
            val failure = BleOpGuard.guard { ok = gatt?.readCharacteristic(ch) ?: false }
            if (failure != null) {
                onLog("TX readCharacteristic failed ($failure) on ${device.address}")
                recordConnectFailure()
                closeNow(failure)
                return
            }
            if (!ok) {
                closeNow("identity_read_start_failed")
            }
        }

        private var lastAppliedBackoffMs: Long = OutboundRetryPolicy.DEFAULT_BACKOFF_SCHEDULE_MS[0]

        private fun recordConnectFailure() {
            val now = System.currentTimeMillis()
            val backoffMs = retryPolicy.recordFailure(peerUserId, device.address, now)
            lastAppliedBackoffMs = backoffMs
            peerRegistry.onPeerConnectFailed(peerUserId, backoffMs)
        }

        private fun recordOverflowMiss() {
            val now = System.currentTimeMillis()
            val backoffMs = retryPolicy.recordOverflowMiss(device.address, now)
            lastAppliedBackoffMs = backoffMs
            peerRegistry.onPeerConnectFailed(peerUserId, backoffMs)
            onLog("Overflow advert without SERVICE_LINKUP on ${device.address}; backing off 10 min")
        }

        private fun handleIdentityRead(status: Int, value: ByteArray) {
            if (closed) return
            if (status != BluetoothGatt.GATT_SUCCESS) {
                closeNow("identity_read_status_$status")
                return
            }
            val parsed = IdentityCodec.decode(value)
            if (parsed == null) {
                onLog("RX invalid IDENTITY from ${device.address} (${value.size} B)")
                closeNow("invalid_identity")
                return
            }
            if (parsed.userId == relayEngine.ownUserId) {
                closeNow("self_seen")
                return
            }
            peerUserId = parsed.userId
            peerRegistry.onIdentityResolved(device.address, parsed, initialRssi)
            val now = System.currentTimeMillis()
            connectionController.recordLinkUpAdvert(parsed.userId.toHex(), now)?.let { density ->
                relayEngine.setLocalDensity(density)
                onLinkUpDensityChanged?.invoke(density)
            }
            lastPeerSeenLogMs[parsed.userId] = now
            logV1?.peerSeen(parsed.userId, initialRssi)
            onPeerUpdated()
            onLog("Peer identified: ${parsed.userId.shortHex()} rssi=$initialRssi")

            if (peerRegistry.isBlocked(parsed.userId)) {
                onLog("Demo obstacle active -> skipping transfer to ${parsed.userId.shortHex()}")
                peerRegistry.onPeerDrained(parsed.userId)
                disconnectGracefully()
                return
            }
            drainNextFrame()
        }

        private fun drainNextFrame() {
            val peer = peerUserId ?: return closeNow("no_peer_id")
            if (peerRegistry.isBlocked(peer)) {
                peerRegistry.onPeerDrained(peer)
                disconnectGracefully()
                return
            }
            val eligible = relayEngine.eligibleFramesFor(peer)
            if (eligible.isEmpty()) {
                // §3.3: Disconnect once no frame is eligible + 10 s cooldown.
                retryPolicy.recordSuccess(peer, device.address)
                peerRegistry.onPeerDrained(peer)
                disconnectGracefully()
                return
            }
            val next = eligible.first()
            val seq = frameSeqCounter.getAndIncrement() and 0xFFFF
            currentFrame = next
            currentChunks = ChunkCodec.splitFrame(next.encodedBytes, seq, usableWriteSize)
            currentChunkIdx = 0
            logV1?.txFrame(next.frame, peer, currentChunks.size)
            writeCurrentChunk()
        }

        @SuppressLint("MissingPermission")
        @Suppress("DEPRECATION")
        private fun writeCurrentChunk() {
            val g = gatt ?: return closeNow("no_gatt")
            val ch = inboxChar ?: return closeNow("no_inbox_char")
            val payload = currentChunks[currentChunkIdx]
            // BUGHUNT-2 (BH2-02): the write is the hottest BLE call in the app and the one most likely
            // to land after BLUETOOTH_CONNECT was revoked (the user is in Settings, the phone is in a
            // pocket overnight and the permission is auto-revoked). Uncaught, it killed the process.
            var started = false
            val failure = BleOpGuard.guard {
                started = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    g.writeCharacteristic(ch, payload, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                        android.bluetooth.BluetoothStatusCodes.SUCCESS
                } else {
                    ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    ch.value = payload
                    g.writeCharacteristic(ch)
                }
            }
            if (failure != null) {
                onLog("TX writeCharacteristic failed ($failure) at chunk $currentChunkIdx")
                recordConnectFailure()
                closeNow(failure)
                return
            }
            if (!started) {
                onLog("TX writeCharacteristic returned false at chunk $currentChunkIdx")
                recordConnectFailure()
                closeNow("write_start_failed")
            }
        }

        @SuppressLint("MissingPermission")
        private fun disconnectGracefully() {
            try {
                gatt?.disconnect()
            } catch (_: SecurityException) {
            }
            handler.postDelayed({ closeNow("drain_complete") }, 500L)
        }

        private fun refreshGattCacheBestEffort(g: BluetoothGatt?) {
            if (g == null) return
            runCatching {
                val method = g.javaClass.getMethod("refresh")
                val ok = method.invoke(g) as? Boolean
                onLog("Best-effort gatt.refresh() on ${device.address} -> $ok")
            }
        }

        @SuppressLint("MissingPermission")
        fun closeNow(reason: String) {
            if (closed) return
            closed = true
            val outcome = classifyDisconnectOutcome(reason, hasPartialFrame())
            if (outcome != "ok" && reason != "client_stopped") {
                connectionController.recordConnectFailureOutcome()
            }
            val durMs = (System.currentTimeMillis() - startedAtMs).coerceAtLeast(0L)
            logV1?.gattDisconnect(
                peerId = peerUserId,
                reason = reason,
                extra = linkedMapOf(
                    "purpose" to purpose(),
                    "outcome" to outcome,
                    "frames_tx" to framesTx,
                    "dur_ms" to durMs,
                ),
            )
            handler.removeCallbacks(sessionTimeoutRunnable)
            handler.removeCallbacks(mtuFallbackRunnable)
            activeSessions.remove(device.address)
            if (OutboundRetryPolicy.shouldRefreshGattCache(reason)) {
                refreshGattCacheBestEffort(gatt)
            }
            try {
                gatt?.disconnect()
            } catch (_: SecurityException) {
            }
            try {
                gatt?.close()
            } catch (_: SecurityException) {
            }
            gatt = null

            if (reason == "client_stopped") return
            scheduleRankedPass()
            val peer = peerUserId
            if (OutboundRetryPolicy.isErrorDisconnectReason(reason)) {
                // RC-4b: schedule retry timer after 3/6/12s backoff without relying on throttled scan callbacks
                val stillHasWork = peer == null || relayEngine.hasEligibleFramesFor(peer)
                if (stillHasWork) {
                    scheduleRetryDrain(lastAppliedBackoffMs + retryPolicy.retryTimerPadMs)
                }
            } else if ((reason == "drain_complete" || reason == "disconnected") && peer != null) {
                // RC-4a: re-drain promptly if a new frame was queued during the 500 ms disconnectGracefully window
                if (relayEngine.hasEligibleFramesFor(peer) && peerRegistry.canConnectForTransfer(peer, true)) {
                    scheduleRetryDrain(retryPolicy.reDrainDelayMs)
                }
            }
        }
    }

    companion object {
        /** BH2-04: synthetic error code for a scan start that threw instead of calling onScanFailed. */
        private const val SCAN_ERROR_START_FAILED = -1

        internal fun classifyDisconnectOutcome(reason: String, hasPartialFrame: Boolean): String = when {
            reason == "timeout" -> "timeout"
            reason == "drain_complete" || reason == "disconnected" || reason == "client_stopped" || reason == "self_seen" ->
                if (hasPartialFrame) "aborted_mid_frame" else "ok"
            hasPartialFrame -> "aborted_mid_frame"
            else -> "connect_failed"
        }
    }
}
