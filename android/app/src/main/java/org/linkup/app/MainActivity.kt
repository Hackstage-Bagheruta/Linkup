package org.linkup.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.Color
import android.graphics.Typeface
import android.os.Bundle
import android.os.IBinder
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.linkup.app.ble.BlePermissions
import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.ble.LinkUpLogFileProvider
import org.linkup.app.ble.LinkUpUiListener
import org.linkup.app.protocol.Bytes8
import org.linkup.app.ui.CompassSensorTracker
import org.linkup.app.ui.QrCodeRenderer
import org.linkup.app.ui.QrScanActivity
import org.linkup.app.ui.RadarCanvasView

/** Three-tab LinkUp interface for offline discovery, messaging, and stage updates. */
class MainActivity : Activity(), LinkUpUiListener {
    private var bleService: LinkUpBleService? = null
    private var bound = false
    private var activeTab = 0
    private var currentHeadingDeg = 0.0
    private var notificationsAskedOnce = false
    private var lastQrUriRendered: String? = null
    private var lastQrStatus: String = ""

    private lateinit var compassTracker: CompassSensorTracker

    // Top bar
    private lateinit var statusBarView: TextView
    private lateinit var crowdPillView: TextView
    private lateinit var toggleBleBtn: Button
    private lateinit var tabButtons: List<Button>
    private lateinit var tabContainers: List<View>

    // Tab 0: Radar
    private lateinit var radarCanvas: RadarCanvasView
    private lateinit var radarFriendsView: TextView
    private lateinit var radarHllView: TextView
    private lateinit var radarRelaysView: TextView

    // Tab 1: Chat
    private lateinit var pairedPickerContainer: LinearLayout
    private lateinit var msgTargetInput: EditText
    private lateinit var msgTextInput: EditText
    private lateinit var messagesView: TextView
    private lateinit var blockPeerInput: EditText
    private lateinit var exportLogBtn: Button
    private lateinit var logsView: TextView

    // Tab 2: QR & Alerts
    private lateinit var qrImageView: ImageView
    private lateinit var qrUriView: TextView
    private lateinit var qrStatusView: TextView
    private lateinit var pairInput: EditText
    private lateinit var bcastTextInput: EditText
    private lateinit var broadcastsView: TextView

    // Tab 3: Stages / Widget
    private lateinit var activeStageLabel: TextView
    private lateinit var stageCardsContainer: LinearLayout
    private lateinit var stageNameInput: EditText
    private lateinit var stageActInput: EditText

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, service: IBinder?) {
            val svc = (service as LinkUpBleService.LocalBinder).service
            bleService = svc
            bound = true
            svc.addListener(this@MainActivity)
            renderState()
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            bleService?.removeListener(this@MainActivity)
            bleService = null
            bound = false
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(buildRootUi())
        selectTab(0)

        compassTracker = CompassSensorTracker(this) { heading ->
            currentHeadingDeg = heading
            runOnUiThread { updateRadarOnly() }
        }

        val intent = Intent(this, LinkUpBleService::class.java)
        bindService(intent, connection, Context.BIND_AUTO_CREATE)
    }

    override fun onResume() {
        super.onResume()
        compassTracker.start()
        renderState()
    }

    override fun onPause() {
        compassTracker.stop()
        super.onPause()
    }

    override fun onDestroy() {
        if (bound) {
            bleService?.removeListener(this)
            unbindService(connection)
            bound = false
        }
        super.onDestroy()
    }

    /**
     * Decouples optional POST_NOTIFICATIONS from required BLE permissions (task 8d8abc0c):
     * asks POST_NOTIFICATIONS at most once, never loops if denied, and starts BLE whenever
     * core BLE permissions are granted.
     */
    private fun startBleService() {
        val missingBle = BlePermissions.missingBlePermissions(this)
        if (missingBle.isNotEmpty()) {
            val ask = if (!notificationsAskedOnce) {
                notificationsAskedOnce = true
                BlePermissions.missingPermissions(this, includeOptionalNotifications = true)
            } else {
                missingBle
            }
            requestPermissions(ask.toTypedArray(), REQ_BLE_PERMS)
            return
        }
        if (!notificationsAskedOnce) {
            notificationsAskedOnce = true
            val missingOpt = BlePermissions.missingPermissions(this, includeOptionalNotifications = true)
            if (missingOpt.isNotEmpty()) {
                requestPermissions(missingOpt.toTypedArray(), REQ_BLE_PERMS)
                // Also start BLE immediately without waiting on optional notification permission
            }
        }
        val intent = Intent(this, LinkUpBleService::class.java)
        startForegroundService(intent)
        bleService?.startBleTransport()
        renderState()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_BLE_PERMS && BlePermissions.hasAllBlePermissions(this)) {
            val intent = Intent(this, LinkUpBleService::class.java)
            startForegroundService(intent)
            bleService?.startBleTransport()
        }
        renderState()
    }

    @Suppress("DEPRECATION")
    @Deprecated("Deprecated in Activity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_QR_SCAN && resultCode == RESULT_OK) {
            val uri = data?.getStringExtra(QrScanActivity.EXTRA_QR_URI)?.trim()
            if (!uri.isNullOrEmpty()) {
                lastQrStatus = bleService?.importQrUri(uri) ?: "Service not ready"
                AlertDialog.Builder(this).setMessage(lastQrStatus).setPositiveButton("OK", null).show()
                renderState()
            }
        }
    }

    override fun onStateChanged() {
        runOnUiThread { renderState() }
    }

    private fun selectTab(idx: Int) {
        activeTab = idx
        tabContainers.forEachIndexed { i, v ->
            v.visibility = if (i == idx) View.VISIBLE else View.GONE
        }
        tabButtons.forEachIndexed { i, btn ->
            btn.setBackgroundColor(if (i == idx) Color.parseColor("#0284C7") else Color.parseColor("#1E293B"))
            btn.setTextColor(Color.WHITE)
        }
        renderState()
    }

    private fun updateRadarOnly() {
        val svc = bleService ?: return
        val pairedLive = svc.peerRegistry.snapshots().filter { it.isPaired }
        radarCanvas.updateRadar(currentHeadingDeg, pairedLive)
    }

    private fun renderState() {
        val svc = bleService ?: return
        val running = svc.isTransportRunning
        statusBarView.text = if (running) {
            "100% Offline  ·  Direct BLE · ${svc.ownUserId.shortHex()}"
        } else {
            "100% Offline  ·  BLE paused"
        }
        statusBarView.setTextColor(if (running) Color.parseColor("#22C55E") else Color.parseColor("#F59E0B"))
        toggleBleBtn.text = if (running) "Stop BLE" else "Start BLE"

        val totalCrowd = svc.crowdTotalEstimate()
        crowdPillView.text = "Passive HLL: ~${totalCrowd.estimatedCount}"

        val allPeers = svc.peerRegistry.snapshots()
        val pairedLive = allPeers.filter { it.isPaired }
        val unpairedRelays = allPeers.filter { !it.isPaired }
        val blocked = svc.peerRegistry.blockedPeerIds()

        // Tab 0: Radar (paired friends only per TEST_MATRIX F2-06)
        radarCanvas.updateRadar(currentHeadingDeg, pairedLive)
        radarFriendsView.text = if (pairedLive.isEmpty()) {
            "No friends nearby"
        } else {
            pairedLive.joinToString("\n") { p ->
                "${p.displayName} · ${p.proximity} · ${"%.1f".format(p.distanceM)} m"
            }
        }
        radarHllView.text = "Active stage (${svc.activeStageName}) HLL: ${svc.stageWidgetStore.crowdAggregator.estimateStage(svc.activeStageName).estimatedCount} devices · Festival HLL union: ${totalCrowd.estimatedCount} (${totalCrowd.crowdLevel}, p=11 / 2048 B/stage)"
        radarRelaysView.text = if (unpairedRelays.isEmpty()) {
            "Nearby unpaired relays: 0"
        } else {
            "Nearby unpaired relays (${unpairedRelays.size}, hidden from friend radar per F2-06):\n" +
                unpairedRelays.joinToString("\n") { p ->
                    val blk = if (blocked.contains(p.userId)) " [OBSTACLE]" else ""
                    "• ${p.displayName} (${p.userId.shortHex()}) ${p.lastRssi} dBm$blk"
                }
        }

        // Tab 1: Chat (paired-only recipient picker per F2-06)
        pairedPickerContainer.removeAllViews()
        val pairedMap = svc.peerRegistry.pairedFriends()
        if (pairedMap.isEmpty()) {
            pairedPickerContainer.addView(darkLabel("No paired friends yet — pair in QR tab first."))
        } else {
            for ((uid, name) in pairedMap) {
                val btn = Button(this).apply {
                    text = "$name (${uid.shortHex()})"
                    setBackgroundColor(Color.parseColor("#1E293B"))
                    setTextColor(Color.parseColor("#38BDF8"))
                    setOnClickListener { msgTargetInput.setText(uid.toHex()) }
                }
                pairedPickerContainer.addView(btn)
            }
        }

        val msgs = svc.getMessagesSnapshot()
        messagesView.text = if (msgs.isEmpty()) {
            "Messages: (none yet)"
        } else {
            msgs.takeLast(14).joinToString("\n\n") { m ->
                val ack = m.deliveredTrace?.let { "\n  \u2713 Delivered via $it" } ?: ""
                "[${m.hopTraceDisplay}]\n${m.text}$ack"
            }
        }
        val (logLines, logBytes) = svc.logV1Summary()
        exportLogBtn.text = "Export log ($logLines ev · ${logBytes / 1024} KB)"
        logsView.text = svc.getLogsSnapshot().takeLast(20).joinToString("\n")

        // Tab 2: QR & Alerts
        val pairUri = svc.ownPairQrUri()
        qrUriView.text = pairUri
        if (pairUri != lastQrUriRendered) {
            lastQrUriRendered = pairUri
            runCatching { QrCodeRenderer.renderQrBitmap(pairUri, 440) }.getOrNull()?.let {
                qrImageView.setImageBitmap(it)
            }
        }
        qrStatusView.text = lastQrStatus
        val bcasts = svc.getBroadcastsSnapshot()
        broadcastsView.text = if (bcasts.isEmpty()) {
            "Verified Organizer Broadcasts: (none yet)"
        } else {
            bcasts.takeLast(8).joinToString("\n\n") { b ->
                "\u2713 ${b.organizerLabel} [${b.hopTraceDisplay}] (${b.kind}):\n${b.body}"
            }
        }

        // Tab 3: Attendee Stages / Widget (organizer crowd 0..4 side-by-side with local HLL per F3-05)
        activeStageLabel.text = "Passive HLL currently logging to: ${svc.activeStageName}"
        stageCardsContainer.removeAllViews()
        for (card in svc.stageCardsSnapshot()) {
            val cardBox = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                setBackgroundColor(Color.parseColor("#1E293B"))
                setPadding(20, 16, 20, 16)
                val lp = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = 14 }
                layoutParams = lp
            }
            val header = TextView(this).apply {
                text = "${card.stage} — ${card.act}"
                setTextColor(Color.WHITE)
                textSize = 15f
                setTypeface(null, Typeface.BOLD)
            }
            val nextTxt = card.next?.let { "Next: $it" } ?: "Next: TBA"
            val qTxt = card.queueMin?.let { "Queue: ${it} min" } ?: "Queue: —"
            val orgTxt = card.organizerCrowd?.let { "Organizer crowd: $it/4" } ?: "Organizer crowd: —"
            val hllTxt = "Local HLL: ${card.localHllCount} (${card.localHllLevel})"
            val details = TextView(this).apply {
                text = "$nextTxt  ·  $qTxt\n$orgTxt  |  $hllTxt"
                setTextColor(Color.parseColor("#CBD5E1"))
                textSize = 12f
                setPadding(0, 6, 0, 8)
            }
            val selectStageBtn = Button(this).apply {
                text = if (card.stage == svc.activeStageName) "\u2713 Active HLL Stage" else "Set Active Stage"
                setBackgroundColor(Color.parseColor("#0F172A"))
                setTextColor(Color.parseColor("#38BDF8"))
                setOnClickListener { svc.setActiveStage(card.stage) }
            }
            cardBox.addView(header)
            cardBox.addView(details)
            cardBox.addView(selectStageBtn)
            stageCardsContainer.addView(cardBox)
        }
    }

    private fun buildRootUi(): LinearLayout {
        val outer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0B1020"))
        }

        // Top header bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0F172A"))
            setPadding(20, 18, 20, 12)
        }
        val titleRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val appTitle = TextView(this).apply {
            text = "LinkUp"
            setTextColor(Color.WHITE)
            textSize = 20f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        toggleBleBtn = Button(this).apply {
            text = "Start BLE"
            setBackgroundColor(Color.parseColor("#0284C7"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                if (bleService?.isTransportRunning == true) {
                    bleService?.stopBleTransport()
                } else {
                    startBleService()
                }
            }
        }
        titleRow.addView(appTitle)
        titleRow.addView(toggleBleBtn)

        statusBarView = TextView(this).apply {
            text = "Binding BLE service..."
            setTextColor(Color.parseColor("#F59E0B"))
            textSize = 12f
        }
        crowdPillView = TextView(this).apply {
            text = "HLL Passive Crowd: 0 nearby"
            setTextColor(Color.parseColor("#38BDF8"))
            textSize = 12f
        }
        val pairing = buildQrAlertsTab()
        val logs = buildLogsPanel()
        val actions = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        for ((label, onClick) in listOf<Pair<String, () -> Unit>>(
            "Scan QR" to { scanQr() },
            "My QR" to { showPanel("My QR", pairing) },
            "Logs" to { showPanel("Logs", logs) },
        )) {
            actions.addView(Button(this).apply {
                text = label
                isAllCaps = false
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                setOnClickListener { onClick() }
            })
        }
        topBar.addView(titleRow)
        topBar.addView(actions)
        topBar.addView(statusBarView)
        topBar.addView(crowdPillView)
        outer.addView(topBar)

        // Tab strip
        val tabStrip = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        val labels = listOf("Radar", "Messages", "Stages")
        tabButtons = labels.mapIndexed { i, lbl ->
            Button(this).apply {
                text = lbl
                isAllCaps = false
                textSize = 12f
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
                setOnClickListener { selectTab(i) }
            }.also { tabStrip.addView(it) }
        }

        // Scrollable tab body
        val scroll = ScrollView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
        }
        val bodyHost = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(20, 16, 20, 24)
        }
        val t0 = buildRadarTab()
        val t1 = buildChatTab()
        val t2 = buildQrAlertsTab()
        val t3 = buildStagesTab()
        tabContainers = listOf(t0, t1, t2)
        tabContainers.forEach { bodyHost.addView(it) }
        scroll.addView(bodyHost)
        outer.addView(scroll)
        outer.addView(tabStrip)

        return outer
    }

    private fun buildRadarTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        radarCanvas = RadarCanvasView(this@MainActivity)
        addView(radarCanvas)

        radarFriendsView = darkLabel("Paired friends nearby: (none)").apply { setPadding(0, 12, 0, 8) }
        radarHllView = darkLabel("HLL Passive Crowd: 0").apply {
            setTextColor(Color.parseColor("#38BDF8"))
            setPadding(0, 8, 0, 8)
        }
        addView(radarFriendsView)
        addView(radarHllView)
        addView(Button(this@MainActivity).apply {
            text = "Reset Passive HLL Counter"
            setBackgroundColor(Color.parseColor("#1E293B"))
            setTextColor(Color.WHITE)
            setOnClickListener { bleService?.resetPassiveCrowdCounter() }
        })
        radarRelaysView = darkLabel("Nearby unpaired relays: 0").apply {
            setTextColor(Color.parseColor("#94A3B8"))
            setPadding(0, 12, 0, 8)
        }
        addView(radarRelaysView)
    }

    private fun showPanel(title: String, panel: View) {
        (panel.parent as? ViewGroup)?.removeView(panel)
        val scroll = ScrollView(this).apply { addView(panel) }
        AlertDialog.Builder(this).setTitle(title).setView(scroll).setPositiveButton("Close", null).show()
    }

    @Suppress("DEPRECATION")
    private fun scanQr() {
        startActivityForResult(Intent(this, QrScanActivity::class.java), REQ_QR_SCAN)
    }

    private fun buildChatTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(sectionHeader("Paired Friends (Tap to Message)"))
        pairedPickerContainer = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.VERTICAL }
        addView(pairedPickerContainer)

        msgTargetInput = darkEditText("Recipient user_id (16 hex)")
        msgTextInput = darkEditText("Offline message (1..280 UTF-8 bytes)")
        addView(msgTargetInput)
        addView(msgTextInput)
        addView(Button(this@MainActivity).apply {
            text = "Send Offline MSG (NEEDS_RECEIPT)"
            setBackgroundColor(Color.parseColor("#0284C7"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                val targetHex = msgTargetInput.text.toString().trim()
                val text = msgTextInput.text.toString().trim()
                if (targetHex.length == 16 && text.isNotEmpty()) {
                    runCatching { Bytes8.fromHex(targetHex) }.getOrNull()?.let { uid ->
                        if (uid.isValidUserId()) {
                            bleService?.sendMessage(uid, text)
                            msgTextInput.text.clear()
                        }
                    }
                }
            }
        })

        addView(sectionHeader("Messages & Hop Trace"))
        messagesView = darkLabel("Messages: (none)")
        addView(messagesView)

    }

    private fun buildLogsPanel(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(sectionHeader("Demo obstacle filter"))
        blockPeerInput = darkEditText("Peer user_id to block direct link (16 hex)")
        addView(blockPeerInput)
        val blkRow = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.HORIZONTAL }
        blkRow.addView(Button(this@MainActivity).apply {
            text = "Block Direct"
            setOnClickListener {
                runCatching { Bytes8.fromHex(blockPeerInput.text.toString().trim()) }.getOrNull()?.let {
                    bleService?.setDemoBlockedPeer(it, true)
                }
            }
        })
        blkRow.addView(Button(this@MainActivity).apply {
            text = "Unblock"
            setOnClickListener {
                runCatching { Bytes8.fromHex(blockPeerInput.text.toString().trim()) }.getOrNull()?.let {
                    bleService?.setDemoBlockedPeer(it, false)
                }
            }
        })
        addView(blkRow)

        addView(sectionHeader("BLE Transport Log (LOG-v1 JSONL)"))
        val logBtnRow = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.HORIZONTAL }
        exportLogBtn = Button(this@MainActivity).apply {
            text = "Export log (.jsonl)"
            setBackgroundColor(Color.parseColor("#0284C7"))
            setTextColor(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            setOnClickListener {
                val svc = bleService ?: return@setOnClickListener
                val shareIntent = LinkUpLogFileProvider.buildExportIntent(this@MainActivity, svc.ownUserId.shortHex())
                startActivity(shareIntent)
            }
        }
        val clearLogBtn = Button(this@MainActivity).apply {
            text = "Clear log"
            setBackgroundColor(Color.parseColor("#334155"))
            setTextColor(Color.WHITE)
            setOnClickListener { bleService?.clearEventLog() }
        }
        logBtnRow.addView(exportLogBtn)
        logBtnRow.addView(clearLogBtn)
        addView(logBtnRow)
        logsView = darkLabel("").apply {
            typeface = Typeface.MONOSPACE
            textSize = 10f
            setTextColor(Color.parseColor("#94A3B8"))
        }
        addView(logsView)
    }

    @Suppress("DEPRECATION")
    private fun buildQrAlertsTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(sectionHeader("My Pairing QR (Scan from iPhone/Android)"))
        qrImageView = ImageView(this@MainActivity).apply {
            setBackgroundColor(Color.WHITE)
            setPadding(16, 16, 16, 16)
            layoutParams = LinearLayout.LayoutParams(480, 480).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = 8
                bottomMargin = 8
            }
        }
        addView(qrImageView)

        qrUriView = darkLabel("").apply {
            textSize = 11f
            setTextIsSelectable(true)
            setTextColor(Color.parseColor("#38BDF8"))
        }
        addView(qrUriView)

        addView(Button(this@MainActivity).apply {
            text = "Scan QR"
            setBackgroundColor(Color.parseColor("#0284C7"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                startActivityForResult(Intent(this@MainActivity, QrScanActivity::class.java), REQ_QR_SCAN)
            }
        })

        pairInput = darkEditText("Or paste linkup://pair?... / linkup://org?...")
        addView(pairInput)
        addView(Button(this@MainActivity).apply {
            text = "Import QR URI"
            setBackgroundColor(Color.parseColor("#1E293B"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                val uri = pairInput.text.toString().trim()
                if (uri.isNotEmpty()) {
                    lastQrStatus = bleService?.importQrUri(uri) ?: "Service not ready"
                    pairInput.text.clear()
                    renderState()
                }
            }
        })
        qrStatusView = darkLabel("").apply { setTextColor(Color.parseColor("#22C55E")) }
        addView(qrStatusView)

        addView(sectionHeader("Verified Organizer Broadcasts (Ed25519)"))
        broadcastsView = darkLabel("Verified Organizer Broadcasts: (none)")
        addView(broadcastsView)

        addView(sectionHeader("Demo Organizer Injector (RFC 8032 Test Key 1)"))
        bcastTextInput = darkEditText("Alert text (1..200 B)")
        addView(bcastTextInput)
        addView(Button(this@MainActivity).apply {
            text = "Sign & Broadcast Alert"
            setBackgroundColor(Color.parseColor("#DC2626"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                val text = bcastTextInput.text.toString().trim()
                if (text.isNotEmpty()) {
                    bleService?.sendTestOrganizerAlert(text)
                    bcastTextInput.text.clear()
                }
            }
        })
    }

    private fun buildStagesTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(sectionHeader("Offline Festival Stages & Attendee Widget"))
        activeStageLabel = darkLabel("Passive HLL stage: Main Stage").apply {
            setTextColor(Color.parseColor("#38BDF8"))
            setPadding(0, 4, 0, 12)
        }
        addView(activeStageLabel)

        stageCardsContainer = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.VERTICAL }
        addView(stageCardsContainer)

        addView(sectionHeader("Broadcast Signed Stage Update (Test Key 1)"))
        stageNameInput = darkEditText("Stage name (e.g. Main Stage)")
        stageActInput = darkEditText("Current act (e.g. Midnight Pulse)")
        addView(stageNameInput)
        addView(stageActInput)
        addView(Button(this@MainActivity).apply {
            text = "Sign & Broadcast Stage Update"
            setBackgroundColor(Color.parseColor("#0284C7"))
            setTextColor(Color.WHITE)
            setOnClickListener {
                val st = stageNameInput.text.toString().trim().ifBlank { "Main Stage" }
                val act = stageActInput.text.toString().trim().ifBlank { "Live Set" }
                bleService?.sendTestStageUpdate(st, act, queueMin = 8, crowd = 3)
                stageActInput.text.clear()
            }
        })
    }

    private fun sectionHeader(title: String): TextView = TextView(this).apply {
        text = title
        setTextColor(Color.parseColor("#38BDF8"))
        textSize = 14f
        setTypeface(null, Typeface.BOLD)
        setPadding(0, 16, 0, 6)
    }

    private fun darkLabel(text: String): TextView = TextView(this).apply {
        this.text = text
        setTextColor(Color.parseColor("#E2E8F0"))
        textSize = 13f
    }

    private fun darkEditText(hint: String): EditText = EditText(this).apply {
        this.hint = hint
        setHintTextColor(Color.parseColor("#64748B"))
        setTextColor(Color.WHITE)
        setBackgroundColor(Color.parseColor("#1E293B"))
        setPadding(16, 14, 16, 14)
        layoutParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { bottomMargin = 8 }
    }

    companion object {
        private const val REQ_BLE_PERMS = 101
        private const val REQ_QR_SCAN = 102
    }
}
