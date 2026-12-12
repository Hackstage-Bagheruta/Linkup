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
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.ChunkCodec
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.QueuedFrame
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.signal.AdvertClassifier
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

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
    private val onLog: (String) -> Unit,
) {
    private val handlerThread = HandlerThread("LinkUpBleClient").apply { start() }
    private val handler = Handler(handlerThread.looper)

    private var scanner: BluetoothLeScanner? = null
    @Volatile
    var isScanning: Boolean = false
        private set

    private val activeSessions = ConcurrentHashMap<String, OutboundSession>()
    private val retryPolicy = OutboundRetryPolicy()
    private val lastPeerSeenLogMs = HashMap<Bytes8, Long>()
    private val frameSeqCounter = AtomicInteger(0)

    private var retryDrainScheduledAtMs: Long = Long.MAX_VALUE
    private val retryDrainRunnable = Runnable {
        retryDrainScheduledAtMs = Long.MAX_VALUE
        attemptDrainKnownPeers()
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            handleScanResult(result)
        }

        override fun onBatchScanResults(results: MutableList<ScanResult>) {
            for (r in results) handleScanResult(r)
        }

        override fun onScanFailed(errorCode: Int) {
            isScanning = false
            onLog("BLE scan FAILED errorCode=$errorCode")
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

    @SuppressLint("MissingPermission")
    fun startScanning(): Boolean {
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

        stopScanning()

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

        leScanner.startScan(listOf(filter, overflowFilter), settings, scanCallback)
        isScanning = true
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
        isScanning = false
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
            retryDrainScheduledAtMs = Long.MAX_VALUE
            for (session in activeSessions.values.toList()) {
                session.closeNow("client_stopped")
            }
            activeSessions.clear()
            retryPolicy.clearAll()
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

    @SuppressLint("MissingPermission")
    private fun attemptDrainKnownPeers() {
        val adapter = bluetoothManager.adapter ?: return
        if (!adapter.isEnabled || !BlePermissions.hasConnect(context)) return
        val now = System.currentTimeMillis()
        val snapshots = peerRegistry.snapshots()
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
        if (record.serviceUuids?.any { it.uuid == BleSpec.SERVICE_LINKUP } == true) return false
        val payload = record.getManufacturerSpecificData(IosOverflowArea.APPLE_COMPANY_ID) ?: return false
        if (!IosOverflowArea.isOverflowAdvert(payload)) return false
        val bit = IosOverflowArea.LINKUP_BIT ?: return true
        return IosOverflowArea.isBitSet(payload, bit)
    }

    private fun handleScanResult(result: ScanResult) {
        val device = result.device ?: return
        val addr = device.address ?: return
        val rssi = result.rssi
        val overflowCandidate = isOverflowCandidate(result)
        onAmbientBleSeen(addr, rssi)

        handler.post {
            val cachedUserId = peerRegistry.onScanSeen(addr, rssi)
            if (activeSessions.containsKey(addr)) return@post
            if (activeSessions.size >= BleSpec.MAX_OUTBOUND_CONNECTIONS) return@post

            if (cachedUserId == null) {
                if (retryPolicy.isAddressBackedOff(addr, System.currentTimeMillis())) return@post
                // Unknown MAC (new peer or RPA rotation): connect once to read IDENTITY + drain if eligible.
                startOutboundSession(device, rssi, knownUserId = null, overflowCandidate = overflowCandidate)
            } else {
                val now = System.currentTimeMillis()
                val prevLog = lastPeerSeenLogMs[cachedUserId] ?: 0L
                if (now - prevLog >= 2_000L) {
                    lastPeerSeenLogMs[cachedUserId] = now
                    logV1?.peerSeen(cachedUserId, rssi)
                }
                onPeerUpdated()
                if (retryPolicy.isAddressBackedOff(addr, now)) return@post
                val hasWork = relayEngine.hasEligibleFramesFor(cachedUserId)
                if (peerRegistry.canConnectForTransfer(cachedUserId, hasWork)) {
                    startOutboundSession(device, rssi, knownUserId = cachedUserId)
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
        )
        activeSessions[addr] = session
        session.connect()
    }

    private inner class OutboundSession(
        val device: BluetoothDevice,
        val initialRssi: Int,
        var peerUserId: Bytes8?,
        val overflowCandidate: Boolean = false,
    ) {
        private var gatt: BluetoothGatt? = null
        private var identityChar: BluetoothGattCharacteristic? = null
        private var inboxChar: BluetoothGattCharacteristic? = null
        private var usableWriteSize: Int = BleSpec.usableWriteSize(BleSpec.MIN_MTU)
        private var mtuDone: Boolean = false
        private var closed: Boolean = false

        private var currentFrame: QueuedFrame? = null
        private var currentChunks: List<ByteArray> = emptyList()
        private var currentChunkIdx: Int = 0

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
                        retryPolicy.recordSuccess(peer, device.address)
                        relayEngine.markSentTo(frame.msgId, peer)
                        onFrameHandedOver?.invoke(frame.frame)
                        logV1?.txDone(frame.frame, peer)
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
            gatt = device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
            if (gatt == null) {
                recordConnectFailure()
                closeNow("connect_null")
            }
        }

        @SuppressLint("MissingPermission")
        private fun requestMtu(g: BluetoothGatt) {
            handler.postDelayed(mtuFallbackRunnable, 2_500L)
            val ok = g.requestMtu(BleSpec.REQUESTED_MTU)
            if (!ok) {
                mtuDone = true
                handler.removeCallbacks(mtuFallbackRunnable)
                usableWriteSize = BleSpec.usableWriteSize(BleSpec.MIN_MTU)
                discoverServices()
            }
        }

        @SuppressLint("MissingPermission")
        private fun discoverServices() {
            val ok = gatt?.discoverServices() ?: false
            if (!ok) {
                recordConnectFailure()
                closeNow("discover_start_failed")
            }
        }

        @SuppressLint("MissingPermission")
        private fun readIdentity() {
            val ch = identityChar ?: return closeNow("no_identity_char")
            val ok = gatt?.readCharacteristic(ch) ?: false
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
            lastPeerSeenLogMs[parsed.userId] = System.currentTimeMillis()
            logV1?.peerSeen(parsed.userId, initialRssi)
            onPeerUpdated()
            onLog("Peer identified: ${parsed.displayName} (${parsed.userId.shortHex()}) rssi=$initialRssi")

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
            val started = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeCharacteristic(ch, payload, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                    android.bluetooth.BluetoothStatusCodes.SUCCESS
            } else {
                ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                ch.value = payload
                g.writeCharacteristic(ch)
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
            logV1?.gattDisconnect(peerUserId, reason)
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
}
