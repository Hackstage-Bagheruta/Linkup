package org.linkup.app

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.res.Configuration
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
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

    private val night get() = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    private val canvasColor get() = if (night) Color.BLACK else Color.WHITE
    private val surface get() = Color.parseColor(if (night) "#1C1C1E" else "#F2F2F7")
    private val textColor get() = if (night) Color.WHITE else Color.BLACK
    private val secondary get() = Color.parseColor(if (night) "#A0A0A8" else "#62626A")
    private val accent get() = Color.parseColor(if (night) "#0A84FF" else "#007AFF")

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density + 0.5f).toInt()

    private fun rounded(color: Int, radius: Int = 14) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = dp(radius).toFloat()
    }

    private lateinit var compassTracker: CompassSensorTracker

    // Top bar
    private lateinit var appTitle: TextView
    private lateinit var statusBarView: TextView
    private lateinit var crowdPillView: TextView
    private lateinit var toggleBleBtn: Button
    private lateinit var tabButtons: List<Button>
    private lateinit var tabContainers: List<View>

    // Tab 0: Radar
    private lateinit var radarCanvas: RadarCanvasView
    private lateinit var radarFriendsView: TextView

    // Tab 1: Chat
    private lateinit var pairedPickerContainer: LinearLayout
    private lateinit var messagesView: TextView
    private lateinit var blockPeerInput: EditText
    private lateinit var logSummary: TextView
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
        actionBar?.hide()
        setContentView(buildRootUi().apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) setOnApplyWindowInsetsListener { view, insets ->
                val bars = insets.getInsets(
                    WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
                )
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                insets
            }
        })
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) window.insetsController?.setSystemBarsAppearance(
            if (night) 0 else android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
            android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS or
                android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS,
        )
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
        appTitle.text = tabButtons[idx].text
        tabContainers.forEachIndexed { i, v ->
            v.visibility = if (i == idx) View.VISIBLE else View.GONE
        }
        tabButtons.forEachIndexed { i, btn ->
            btn.isSelected = i == idx
            btn.background = rounded(if (i == idx) accent else surface, 24)
            val tint = if (i == idx) Color.WHITE else textColor
            btn.setTextColor(tint)
            btn.compoundDrawables.filterNotNull().forEach { it.setTint(tint) }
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

        // Tab 0: Radar (paired friends only per TEST_MATRIX F2-06)
        radarCanvas.updateRadar(currentHeadingDeg, pairedLive)
        radarFriendsView.text = if (pairedLive.isEmpty()) {
            "No friends nearby"
        } else {
            pairedLive.joinToString("\n") { p ->
                "${p.displayName} · ${p.proximity} · ${"%.1f".format(p.distanceM)} m\nDirect BLE · ${p.userId.shortHex()}"
            }
        }
        // Tab 1: Chat (paired-only recipient picker per F2-06)
        pairedPickerContainer.removeAllViews()
        val pairedMap = svc.peerRegistry.pairedFriends()
        if (pairedMap.isEmpty()) {
            pairedPickerContainer.addView(darkLabel("No Paired Friends Yet"))
        } else {
            for ((uid, name) in pairedMap) {
                val btn = Button(this).apply {
                    val nearby = pairedLive.firstOrNull { it.userId == uid }
                    val distance = nearby?.let { " · ${"%.1f".format(it.distanceM)} m" }.orEmpty()
                    text = "$name$distance"
                    isAllCaps = false
                    gravity = Gravity.START or Gravity.CENTER_VERTICAL
                    background = rounded(surface)
                    setTextColor(accent)
                    setOnClickListener { showComposer(uid, name) }
                }
                pairedPickerContainer.addView(btn)
            }
        }

        val msgs = svc.getMessagesSnapshot()
        messagesView.text = if (msgs.isEmpty()) {
            "Messages: (none yet)"
        } else {
            msgs.takeLast(14).joinToString("\n\n") { m ->
                val receipt = m.deliveredTrace?.let { "\n✓ Delivered · $it" }
                    ?: if (m.isOutgoing) "\n◷ Pending" else ""
                "${m.text}\nHop Trace: ${m.hopTraceDisplay}$receipt"
            }
        }
        val (logLines, logBytes) = svc.logV1Summary()
        logSummary.text = "Device ID: ${svc.ownUserId.shortHex()} · $logLines events · ${logBytes / 1024} KB / 5 MB"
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
            "No organizer broadcasts yet"
        } else {
            bcasts.takeLast(8).joinToString("\n\n") { b ->
                "${b.organizerLabel} · Ed25519 Verified\n${b.body}\nHop Trace: ${b.hopTraceDisplay}"
            }
        }

        // Tab 3: Attendee Stages / Widget (organizer crowd 0..4 side-by-side with local HLL per F3-05)
        activeStageLabel.text = "Passive HLL · ${svc.activeStageName}"
        stageCardsContainer.removeAllViews()
        for (card in svc.stageCardsSnapshot()) {
            val cardBox = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                background = rounded(surface)
                setPadding(dp(12), dp(10), dp(12), dp(10))
                val lp = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { bottomMargin = 14 }
                layoutParams = lp
            }
            val header = TextView(this).apply {
                text = "${card.stage} — ${card.act}"
                setTextColor(textColor)
                textSize = 15f
                setTypeface(null, Typeface.BOLD)
            }
            val nextTxt = card.next?.let { "Next: $it" } ?: "Next: TBA"
            val qTxt = card.queueMin?.let { "Queue: ${it} min" } ?: "Queue: —"
            val orgTxt = card.organizerCrowd?.let { "Organizer crowd: $it/4" } ?: "Organizer crowd: —"
            val hllTxt = "~${card.localHllCount} HLL"
            val verification = if (card.createdAt > 0) "\n✓ Ed25519 Verified" else ""
            val details = TextView(this).apply {
                text = "$nextTxt · $qTxt\n$orgTxt · $hllTxt$verification"
                setTextColor(secondary)
                textSize = 12f
                setPadding(0, 6, 0, 8)
            }
            val selectStageBtn = Button(this).apply {
                text = if (card.stage == svc.activeStageName) "\u2713 Active HLL Stage" else "Set Active Stage"
                setBackgroundColor(surface)
                setTextColor(accent)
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
            setBackgroundColor(canvasColor)
        }

        // Top header bar
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(surface)
            setPadding(dp(16), dp(6), dp(16), dp(6))
        }
        val titleRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        appTitle = TextView(this).apply {
            text = "Radar"
            setTextColor(textColor)
            textSize = 30f
            setTypeface(null, Typeface.BOLD)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }
        toggleBleBtn = Button(this).apply {
            text = "Start BLE"
            background = rounded(accent, 24)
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
            setTextColor(accent)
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
        val tabStrip = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(8), dp(4), dp(8), dp(4))
            setBackgroundColor(surface)
        }
        val labels = listOf("Radar", "Messages", "Stages")
        val icons = listOf(R.drawable.ic_tab_radar, R.drawable.ic_tab_messages, R.drawable.ic_tab_stages)
        tabButtons = labels.mapIndexed { i, lbl ->
            Button(this).apply {
                text = lbl
                isAllCaps = false
                setCompoundDrawablesWithIntrinsicBounds(0, icons[i], 0, 0)
                setPadding(dp(6), dp(6), dp(6), dp(3))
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
            setPadding(dp(16), dp(12), dp(16), dp(20))
        }
        val t0 = buildRadarTab()
        val t1 = buildChatTab()
        val t2 = buildStagesTab()
        tabContainers = listOf(t0, t1, t2)
        tabContainers.forEach { bodyHost.addView(it) }
        scroll.addView(bodyHost)
        outer.addView(scroll)
        outer.addView(tabStrip)

        return outer
    }

    private fun buildRadarTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        radarCanvas = RadarCanvasView(this@MainActivity).apply {
            background = rounded(surface, 20)
        }
        addView(radarCanvas)

        addView(sectionHeader("Nearby Peers"))
        radarFriendsView = darkLabel("No friends nearby").apply {
            background = rounded(surface)
            setPadding(dp(12), dp(12), dp(12), dp(12))
        }
        addView(radarFriendsView)
    }

    private fun showPanel(title: String, panel: View) {
        (panel.parent as? ViewGroup)?.removeView(panel)
        val scroll = ScrollView(this).apply {
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(8), dp(16), dp(8))
            addView(panel)
        }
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

        addView(sectionHeader("Messages & Hop Trace"))
        messagesView = darkLabel("Messages: (none)")
        addView(messagesView)

    }

    private fun showComposer(recipient: Bytes8, name: String) {
        val message = darkEditText("Message")
        val counter = darkLabel("0/280 B")
        val content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(8), dp(16), dp(8))
            setBackgroundColor(canvasColor)
            addView(message)
            addView(counter)
        }
        val dialog = AlertDialog.Builder(this).setTitle(name).setView(content)
            .setNegativeButton("Cancel", null).setPositiveButton("Send", null).create()
        dialog.setOnShowListener {
            val send = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
            send.isEnabled = false
            message.addTextChangedListener(object : android.text.TextWatcher {
                override fun beforeTextChanged(text: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(text: CharSequence?, start: Int, before: Int, count: Int) {
                    val value = text?.toString()?.trim().orEmpty()
                    val bytes = value.toByteArray(Charsets.UTF_8).size
                    counter.text = "$bytes/280 B"
                    send.isEnabled = bytes in 1..280
                }
                override fun afterTextChanged(text: android.text.Editable?) = Unit
            })
            send.setOnClickListener {
                if (bleService?.sendMessage(recipient, message.text.toString().trim()) != null) {
                    dialog.dismiss()
                }
            }
        }
        dialog.show()
    }

    private fun buildLogsPanel(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        logSummary = darkLabel("")
        addView(logSummary)
        addView(Button(this@MainActivity).apply {
            text = "Reset Passive HLL Counter"
            setOnClickListener { bleService?.resetPassiveCrowdCounter() }
        })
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
        val exportLogBtn = Button(this@MainActivity).apply {
            text = "Export log (.jsonl)"
            background = rounded(accent, 24)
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
            setTextColor(secondary)
        }
        addView(logsView)
    }

    @Suppress("DEPRECATION")
    private fun buildQrAlertsTab(): LinearLayout = LinearLayout(this).apply {
        orientation = LinearLayout.VERTICAL
        addView(sectionHeader("Pair & Keys"))
        qrImageView = ImageView(this@MainActivity).apply {
            setBackgroundColor(Color.WHITE)
            setPadding(16, 16, 16, 16)
            layoutParams = LinearLayout.LayoutParams(dp(210), dp(210)).apply {
                gravity = Gravity.CENTER_HORIZONTAL
                topMargin = 8
                bottomMargin = 8
            }
        }
        addView(qrImageView)

        qrUriView = darkLabel("").apply {
            textSize = 11f
            setTextIsSelectable(true)
            setTextColor(accent)
        }
        addView(qrUriView)
        addView(Button(this@MainActivity).apply {
            text = "Copy Pairing URI"
            isAllCaps = false
            setOnClickListener {
                val uri = bleService?.ownPairQrUri() ?: return@setOnClickListener
                getSystemService(ClipboardManager::class.java)
                    .setPrimaryClip(ClipData.newPlainText("LinkUp pairing URI", uri))
            }
        })
        val displayName = darkEditText("Display name")
        addView(displayName)
        addView(Button(this@MainActivity).apply {
            text = "Save Display Name"
            isAllCaps = false
            setOnClickListener {
                val editedName = displayName.text.toString().trim()
                if (editedName.toByteArray(Charsets.UTF_8).size in 1..32) {
                    bleService?.updateDisplayName(editedName)
                }
            }
        })

        addView(Button(this@MainActivity).apply {
            text = "Scan QR"
            background = rounded(accent, 24)
            setTextColor(Color.WHITE)
            setOnClickListener {
                startActivityForResult(Intent(this@MainActivity, QrScanActivity::class.java), REQ_QR_SCAN)
            }
        })

        pairInput = darkEditText("Or paste linkup://pair?... / linkup://org?...")
        addView(pairInput)
        addView(Button(this@MainActivity).apply {
            text = "Import QR URI"
            background = rounded(surface)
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
            setTextColor(accent)
            setPadding(0, 4, 0, 12)
        }
        addView(activeStageLabel)

        stageCardsContainer = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.VERTICAL }
        addView(stageCardsContainer)

        addView(sectionHeader("Signed Organizer Broadcasts"))
        broadcastsView = darkLabel("No organizer broadcasts yet")
        addView(broadcastsView)

        addView(sectionHeader("Broadcast Signed Stage Update (Test Key 1)"))
        stageNameInput = darkEditText("Stage name (e.g. Main Stage)")
        stageActInput = darkEditText("Current act (e.g. Midnight Pulse)")
        addView(stageNameInput)
        addView(stageActInput)
        addView(Button(this@MainActivity).apply {
            text = "Sign & Broadcast Stage Update"
            background = rounded(accent, 24)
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
        setTextColor(accent)
        textSize = 14f
        setTypeface(null, Typeface.BOLD)
        setPadding(0, 16, 0, 6)
    }

    private fun darkLabel(text: String): TextView = TextView(this).apply {
        this.text = text
        setTextColor(textColor)
        textSize = 13f
    }

    private fun darkEditText(hint: String): EditText = EditText(this).apply {
        this.hint = hint
        setHintTextColor(secondary)
        setTextColor(textColor)
        background = rounded(surface)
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
