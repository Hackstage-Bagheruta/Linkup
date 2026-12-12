package org.linkup.app.ble

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.bluetooth.BluetoothManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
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
import org.linkup.app.protocol.FriendConfirmOutcome
import org.linkup.app.protocol.FriendReqOutcome
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.PairingEngine
import org.linkup.app.protocol.PairingPromptState
import org.linkup.app.protocol.PairingReplayStore
import org.linkup.app.protocol.QrParseResult
import org.linkup.app.protocol.QrPayload
import org.linkup.app.protocol.QrPayloadCodec
import org.linkup.app.protocol.ReceiveOutcome
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.protocol.RelayEventListener
import org.linkup.app.protocol.ResponderConfirmOutcome
import org.linkup.app.protocol.StageUpdate
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.signal.StageCrowdAggregator
import org.linkup.app.signal.TotalCrowdEstimate
import org.linkup.app.widget.LinkUpAppWidgetProvider
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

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
class LinkUpBleService : Service() {
    inner class LocalBinder : Binder() {
        val service: LinkUpBleService get() = this@LinkUpBleService
    }

    private val binder = LocalBinder()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val workerExecutor = Executors.newSingleThreadExecutor()
    private val listeners = CopyOnWriteArrayList<LinkUpUiListener>()
    private val alertNotificationId = AtomicInteger(2000)

    lateinit var identityStore: LocalIdentityStore
        private set
    lateinit var ownUserId: Bytes8
        private set
    lateinit var orgKeyStore: OrgKeyStore
        private set
    lateinit var peerRegistry: PeerSessionRegistry
        private set
    lateinit var relayEngine: RelayEngine
        private set
    lateinit var pairingEngine: PairingEngine
        private set
    lateinit var stageWidgetStore: StageWidgetStore
        private set
    lateinit var logV1: LogV1Logger
        private set

    @Volatile
    var activeStageName: String = "Main Stage"
        private set

    @Volatile
    private var lastAmbientRefreshMs: Long = 0L

    @Volatile
    private var currentRxPeerId: Bytes8? = null

    private var gattServer: LinkUpGattServer? = null
    private var gattClient: LinkUpGattClient? = null

    @Volatile
    var isTransportRunning: Boolean = false
        private set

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
            if (listeners.isEmpty()) return
            val nowMs = System.currentTimeMillis()
            val nowSec = nowMs / 1000L
            var changed = false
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
            if (changed) notifyUi()
            mainHandler.postDelayed(this, PAIRING_TICK_MS)
        }
    }

    private val messagesLock = Any()
    private var pendingPairingNotice: Pair<String, Boolean>? = null
    private var conversationStore: ConversationHistoryStore = ConversationHistoryStore(null)
    private val deliveredBroadcasts = ArrayList<DeliveredBroadcastItem>()
    private val readBroadcastIds = HashSet<Bytes8>()
    private var unlockedOrganizerSigningKey: Pair<Int, ByteArray>? = null
    private val transportLogs = ArrayDeque<String>()

    override fun onCreate() {
        super.onCreate()
        createNotificationChannels()

        identityStore = LocalIdentityStore(this)
        ownUserId = identityStore.getOrCreateUserId()
        orgKeyStore = loadPreloadedOrgKeys()
        peerRegistry = PeerSessionRegistry(
            friendStore = PairedFriendStore(File(filesDir, "friends/paired_v1.dat")),
        )
        stageWidgetStore = StageWidgetStore(StageCrowdAggregator())
        logV1 = LogV1Logger(
            ownUserId = ownUserId,
            store = JsonlRingLogStore(LinkUpLogFileProvider.resolveLogFile(this)),
        )
        loadWidgetSeed()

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

        relayEngine = RelayEngine(
            ownUserId = ownUserId,
            orgKeyStore = orgKeyStore,
            seenPersistence = seenStore,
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
                    appendLog("RX MSG DELIVERED [$trace]: \"$text\"")
                }

                override fun onReceiptDelivered(receiptFrame: LinkUpFrame, ackedMsgId: Bytes8, queuePruned: Boolean) {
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
                        appendLog("Mutual pairing finalized (A) with ${paired.displayName} (${paired.userId.shortHex()})")
                        notifyUi()
                        return
                    }
                    val trace = FrameCodec.formatHopTrace(receiptFrame, ownUserId) { peerRegistry.resolveDisplayName(it) }
                    conversationStore.markDelivered(ackedMsgId, trace)
                    logV1.receiptRx(receiptFrame, ackedMsgId, queuePruned, currentRxPeerId)
                    appendLog("RX RECEIPT for msg=${ackedMsgId.shortHex()} (pruned=$queuePruned) via [$trace]")
                    notifyUi()
                }

                override fun onDirectControlFrameDelivered(frame: LinkUpFrame) {
                    handleDirectControlFrame(frame)
                }

                override fun onBroadcastVerifyResult(frame: LinkUpFrame, ok: Boolean, keyId: Int, reason: DropReason?) {
                    logV1.bcastVerify(frame, ok, keyId, currentRxPeerId, reason?.wireName)
                }

                override fun onBroadcastDelivered(frame: LinkUpFrame, key: OrganizerKey, stageUpdate: StageUpdate?) {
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
                    appendLog("RX VERIFIED BCAST (${key.label}) [$trace]: $body")
                    if (stageUpdate != null) {
                        val applied = stageWidgetStore.applySignedStageUpdate(stageUpdate)
                        if (applied) {
                            persistAndRefreshWidget()
                        }
                    }
                    if (kind == BcastKind.ALERT) {
                        postOfflineOrganizerNotification(key.label, body, frame.hopCount)
                    }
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
            onAmbientBleSeen = { address, _ ->
                stageWidgetStore.observePassiveDevice(activeStageName, address)
                val now = System.currentTimeMillis()
                if (now - lastAmbientRefreshMs >= 1_500L) {
                    lastAmbientRefreshMs = now
                    val est = stageWidgetStore.crowdAggregator.estimateStage(activeStageName).estimatedCount
                    logV1.hllEstimate(activeStageName, est)
                    persistAndRefreshWidget()
                    notifyUi()
                }
            },
            onFrameHandedOver = { frame ->
                if (frame.type == FrameType.MSG && conversationStore.markSent(frame.msgId)) {
                    notifyUi()
                }
            },
            logV1 = logV1,
            onLog = { appendLog(it) },
        )

        persistAndRefreshWidget()
        appendLog("Service initialized: user_id=${ownUserId.toHex()} (${identityStore.getDisplayName()})")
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
        mainHandler.removeCallbacks(autoStartPollRunnable)
        mainHandler.removeCallbacks(expirySweepRunnable)
        mainHandler.removeCallbacks(pairingTickRunnable)
        stopBleTransport()
        gattClient?.shutdown()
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
            mainHandler.removeCallbacks(pairingTickRunnable)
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
                        synchronized(messagesLock) {
                            pendingPairingNotice = "Paired with ${res.friend.displayName}" to false
                        }
                        appendLog("Mutual pairing finalized (B) with ${res.friend.displayName}")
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
            PairingPromptState.Role.INITIATOR_A -> pairingEngine.onInitiatorUserDecline()
            PairingPromptState.Role.RESPONDER_B -> pairingEngine.onResponderUserDecline()
        }
        appendLog("Declined pairing with ${prompt.peerDisplayName}")
        notifyUi()
    }

    private fun handleDirectControlFrame(frame: LinkUpFrame) {
        when (frame.type) {
            FrameType.FRIEND_REQ -> {
                val existing = peerRegistry.friendKeysFor(frame.srcId)
                when (val outcome = pairingEngine.onReceiveFriendReq(frame, existingFriendKeys = existing)) {
                    is FriendReqOutcome.PromptAndAck -> {
                        relayEngine.enqueueDirectFrame(outcome.ackFrame)
                        gattClient?.nudgeKnownPeers()
                        appendLog("RX valid FRIEND_REQ from ${outcome.prompt.peerDisplayName} (SAS=${outcome.prompt.sasCode})")
                        notifyUi()
                    }
                    is FriendReqOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_REQ from ${frame.srcId.shortHex()}")
                    }
                }
            }
            FrameType.FRIEND_ACK -> {
                when (val outcome = pairingEngine.onReceiveFriendAck(frame)) {
                    is FriendAckOutcome.ShowSas -> {
                        appendLog("RX valid FRIEND_ACK from ${outcome.prompt.peerDisplayName} (SAS=${outcome.prompt.sasCode})")
                        notifyUi()
                    }
                    is FriendAckOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_ACK from ${frame.srcId.shortHex()}")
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
                        synchronized(messagesLock) {
                            pendingPairingNotice = "Paired with ${outcome.friend.displayName}" to false
                        }
                        appendLog("Mutual pairing finalized (B) with ${outcome.friend.displayName}")
                        notifyUi()
                    }
                    is FriendConfirmOutcome.HeldPendingConfirm -> {
                        appendLog("Held FRIEND_CONFIRM in pending_confirm for ${frame.srcId.shortHex()}")
                    }
                    is FriendConfirmOutcome.Drop -> {
                        appendLog("drop:${outcome.reason.wireName} FRIEND_CONFIRM from ${frame.srcId.shortHex()}")
                    }
                }
            }
            else -> Unit
        }
    }

    fun updateDisplayName(name: String) {
        val clean = identityStore.setDisplayName(name)
        appendLog("Display name updated: $clean")
        notifyUi()
    }

    fun importQrUri(uri: String): String {
        return when (val res = QrPayloadCodec.parse(uri)) {
            is QrParseResult.Error -> {
                appendLog("QR reject: ${res.message}")
                "Error: ${res.message}"
            }
            is QrParseResult.Ok -> when (val p = res.payload) {
                is QrPayload.FriendPair -> {
                    if (p.isV2 && p.userId != ownUserId) {
                        val reqFrame = pairingEngine.initiateFromV2Qr(p, identityStore.getDisplayName())
                        relayEngine.enqueueDirectFrame(reqFrame)
                        gattClient?.nudgeKnownPeers()
                        appendLog("Sent FRIEND_REQ (v2) -> ${p.displayName} (${p.userId.shortHex()})")
                        notifyUi()
                        "Request sent to ${p.displayName} \u2014 waiting for verification code\u2026"
                    } else {
                        peerRegistry.pairFriend(p.userId, p.displayName)
                        appendLog("Paired friend (v1): ${p.displayName} (${p.userId.toHex()})")
                        notifyUi()
                        "Paired ${p.displayName} (${p.userId.shortHex()})"
                    }
                }
                is QrPayload.OrgKey -> {
                    val ok = orgKeyStore.addOrReplace(OrganizerKey(p.keyId, p.publicKey, p.label))
                    val msg = if (ok) "Added organizer key #${p.keyId} (${p.label})" else "Key store full (max 8)"
                    appendLog(msg)
                    notifyUi()
                    msg
                }
            }
        }
    }

    fun pairFriendHex(userIdHex: String, name: String): String {
        val uid = runCatching { Bytes8.fromHex(userIdHex.trim().lowercase(Locale.US)) }.getOrNull()
            ?: return "Invalid 16-char hex user_id"
        if (!uid.isValidUserId()) return "Reserved user_id rejected"
        peerRegistry.pairFriend(uid, name.trim().ifBlank { uid.shortHex() })
        appendLog("Paired friend: $name (${uid.toHex()})")
        notifyUi()
        return "Paired ${uid.shortHex()}"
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
        val result = FriendDeletionCoordinator.removeFriend(
            peerRegistry = peerRegistry,
            conversationStore = conversationStore,
            peerUserId = peerUserId,
            deleteMessages = deleteMessages,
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

    /** Demo helper: signs and injects a test organizer alert using RFC 8032 test key_id=1 (§7.2). */
    fun sendTestOrganizerAlert(alertText: String): LinkUpFrame {
        val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        return originateAndRecordAlert(keyId = 1, seed32 = testSeed, alertText = alertText)
    }

    fun hasOrganizerSigningKey(): Boolean = synchronized(messagesLock) {
        unlockedOrganizerSigningKey != null
    }

    fun unlockedOrganizerKeyLabel(): String? = synchronized(messagesLock) {
        unlockedOrganizerSigningKey?.let { (kid, _) ->
            orgKeyStore.get(kid)?.label ?: "Organizer #$kid"
        }
    }

    fun hasDemoTestKey1(): Boolean = orgKeyStore.get(1) != null

    /**
     * Unlocks the organizer compose capability only if [seed32Hex] derives a public key
     * present in [orgKeyStore] (LOW-5).
     */
    fun unlockOrganizerSigningKey(seed32Hex: String): String {
        val cleaned = seed32Hex.trim().lowercase(Locale.US)
        val seed32 = runCatching { cleaned.hexToBytes() }.getOrNull()
        if (seed32 == null || seed32.size != 32) {
            return "Error: enter a 64-char hex Ed25519 seed (32 bytes)."
        }
        val derivedPk = Ed25519Crypto.publicKeyFromSeed(seed32)
        val matched = orgKeyStore.all().firstOrNull { it.publicKey.contentEquals(derivedPk) }
            ?: return "Error: seed does not match any trusted key in org_keys."
        synchronized(messagesLock) {
            unlockedOrganizerSigningKey = matched.keyId to seed32
        }
        appendLog("Organizer compose unlocked for key #${matched.keyId} (${matched.label})")
        notifyUi()
        return "Unlocked ${matched.label} (#${matched.keyId})"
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

    private fun originateAndRecordAlert(keyId: Int, seed32: ByteArray, alertText: String): LinkUpFrame {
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

    fun setDemoBlockedPeer(userId: Bytes8, blocked: Boolean) {
        peerRegistry.setBlocked(userId, blocked)
        appendLog("Demo obstacle ${if (blocked) "ENABLED" else "DISABLED"} for peer ${userId.shortHex()}")
        notifyUi()
    }

    fun setActiveStage(stageName: String) {
        if (stageName.isBlank()) return
        activeStageName = stageName
        appendLog("Active HLL stage set: $stageName")
        notifyUi()
    }

    fun resetPassiveCrowdCounter() {
        stageWidgetStore.resetPassiveCrowd()
        logV1.hllEstimate(activeStageName, 0)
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
        stageWidgetStore.crowdAggregator.estimateTotalUnique()

    fun stageCardsSnapshot(): List<StageCardState> =
        stageWidgetStore.snapshot()

    /** Demo helper: signs & injects a §5.4 STAGE_UPDATE BCAST using test key_id=1. */
    fun sendTestStageUpdate(stage: String, act: String, queueMin: Int, crowd: Int): LinkUpFrame {
        val testSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()
        val json = """{"stage":"${escapeJson(stage)}","act":"${escapeJson(act)}","queue_min":$queueMin,"crowd":$crowd}"""
        val frame = relayEngine.originateSignedBroadcast(
            keyId = 1,
            seed32 = testSeed,
            kind = BcastKind.STAGE_UPDATE,
            bodyUtf8 = json,
        )
        stageWidgetStore.applySignedStageUpdate(
            StageUpdate(stage = stage, act = act, queueMin = queueMin, crowd = crowd, createdAt = frame.createdAt)
        )
        persistAndRefreshWidget()
        notifyUi()
        return frame
    }

    private fun escapeJson(s: String): String =
        s.replace("\\", "\\\\").replace("\"", "\\\"")

    private fun loadWidgetSeed() {
        try {
            val json = assets.open("widget-seed.json").bufferedReader(Charsets.UTF_8).use { it.readText() }
            stageWidgetStore.loadSeedJson(json)
            stageWidgetStore.stageNames().firstOrNull()?.let { activeStageName = it }
        } catch (e: Exception) {
            appendLog("Failed reading widget-seed.json: ${e.message}")
        }
    }

    private fun persistAndRefreshWidget() {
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

    fun getMessagesSnapshot(): List<DeliveredMessageItem> = conversationStore.snapshot()

    /** Paired friends sorted by latest sent/received message timestamp descending (iOS parity). */
    fun getSortedPairedFriends(): List<PairedFriendRecord> {
        val friends = peerRegistry.pairedFriendRecords()
        return ConversationSorter.sortPairedFriends(
            friends = friends,
            messages = conversationStore.snapshot(),
            interactionSequenceByPeerId = conversationStore.interactionSequences(),
        )
    }

    fun getMessagesForPeer(peerUserId: Bytes8, friendName: String): List<DeliveredMessageItem> =
        conversationStore.messagesForPeer(peerUserId, friendName)

    fun getBroadcastsSnapshot(): List<DeliveredBroadcastItem> = synchronized(messagesLock) {
        deliveredBroadcasts.toList()
    }

    /** Verified organizer announcements (`BcastKind.ALERT`), newest first (LOW-5). */
    fun getAnnouncementsSnapshot(): List<DeliveredBroadcastItem> = synchronized(messagesLock) {
        deliveredBroadcasts.filter { it.kind == BcastKind.ALERT }.asReversed()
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
                logV1.drop(frameBytes, outcome.reason.wireName, senderPeerId)
                appendLog("RX DROP (${outcome.wireLabel}) from $fromAddress (${frameBytes.size} B)")
            }
            is ReceiveOutcome.Relay -> {
                val f = outcome.relayedFrame
                logV1.relayEnqueue(f, senderPeerId)
                appendLog("RX RELAY msg=${f.msgId.shortHex()} type=${f.type} hop=${f.hopCount}/${f.maxHops}")
            }
            is ReceiveOutcome.Deliver -> {
                logV1.deliver(outcome.frame, senderPeerId)
                appendLog("RX DELIVER msg=${outcome.frame.msgId.shortHex()} type=${outcome.frame.type}")
            }
            is ReceiveOutcome.DeliverAndRelay -> {
                logV1.deliver(outcome.deliveredFrame, senderPeerId)
                logV1.relayEnqueue(outcome.relayedFrame, senderPeerId)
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

    private fun startForegroundCompat() {
        val notification = Notification.Builder(this, CHANNEL_TRANSPORT)
            .setContentTitle("LinkUp Offline BLE Active")
            .setContentText("ID ${ownUserId.shortHex()} · 0 internet · 1-2 hop relay ready")
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setOngoing(true)
            .build()

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID_FOREGROUND,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(NOTIFICATION_ID_FOREGROUND, notification)
            }
        } catch (e: Exception) {
            Log.w(LOG_TAG, "startForeground deferred: ${e.javaClass.simpleName}: ${e.message}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun postOfflineOrganizerNotification(label: String, body: String, hops: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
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
            .setContentTitle("\u2713 Announcement ($label)")
            .setContentText("$body · $hops hop(s) · 0 internet")
            .setStyle(Notification.BigTextStyle().bigText("$body\nVerified Ed25519 · $hops hop(s) · 0 internet"))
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
            "LinkUp BLE Transport",
            NotificationManager.IMPORTANCE_LOW,
        )
        val orgChannel = NotificationChannel(
            CHANNEL_ORGANIZER,
            "Verified Organizer Alerts",
            NotificationManager.IMPORTANCE_HIGH,
        )
        nm.createNotificationChannel(transportChannel)
        nm.createNotificationChannel(orgChannel)
    }

    private fun appendLog(line: String) {
        Log.i(LOG_TAG, line)
        val ts = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        synchronized(messagesLock) {
            if (transportLogs.size >= 120) transportLogs.removeFirst()
            transportLogs.addLast("[$ts] $line")
        }
        notifyUi()
    }

    private fun notifyUi() {
        for (l in listeners) {
            l.onStateChanged()
        }
    }

    companion object {
        private const val LOG_TAG = "LinkUpBle"
        private const val AUTO_START_POLL_MS = 1_500L
        private const val EXPIRY_SWEEP_MS = 15_000L
        private const val PAIRING_TICK_MS = 1_000L
        private const val CHANNEL_TRANSPORT = "linkup_ble_transport"
        private const val CHANNEL_ORGANIZER = "linkup_organizer_alerts"
        private const val NOTIFICATION_ID_FOREGROUND = 1001
    }
}
