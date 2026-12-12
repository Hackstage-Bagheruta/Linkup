package org.linkup.app

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.Typeface
import android.os.Bundle
import android.os.IBinder
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.linkup.app.ble.BlePermissions
import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.ble.LinkUpUiListener
import org.linkup.app.protocol.Bytes8

/**
 * Minimal Airplane-Mode BLE test & demo console for LinkUp Android transport (task 41738b77).
 * Drives LinkUpBleService (Advertiser/Scanner/GATT/1-2 hop Relay/Ed25519 BCAST) with zero internet.
 */
class MainActivity : Activity(), LinkUpUiListener {
    private var bleService: LinkUpBleService? = null
    private var bound = false

    private lateinit var statusView: TextView
    private lateinit var qrUriView: TextView
    private lateinit var peersView: TextView
    private lateinit var messagesView: TextView
    private lateinit var broadcastsView: TextView
    private lateinit var logsView: TextView

    private lateinit var pairInput: EditText
    private lateinit var msgTargetInput: EditText
    private lateinit var msgTextInput: EditText
    private lateinit var bcastTextInput: EditText
    private lateinit var blockPeerInput: EditText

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
        setContentView(buildUi())

        val intent = Intent(this, LinkUpBleService::class.java)
        bindService(intent, connection, Context.BIND_AUTO_CREATE)
    }

    override fun onDestroy() {
        if (bound) {
            bleService?.removeListener(this)
            unbindService(connection)
            bound = false
        }
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_BLE_PERMS && BlePermissions.hasAllBlePermissions(this)) {
            startBleService()
        }
        renderState()
    }

    override fun onStateChanged() {
        runOnUiThread { renderState() }
    }

    private fun startBleService() {
        val missing = BlePermissions.missingPermissions(this)
        if (missing.isNotEmpty()) {
            requestPermissions(missing.toTypedArray(), REQ_BLE_PERMS)
            return
        }
        val intent = Intent(this, LinkUpBleService::class.java)
        startForegroundService(intent)
        bleService?.startBleTransport()
        renderState()
    }

    private fun renderState() {
        val svc = bleService ?: return
        val running = if (svc.isTransportRunning) "RUNNING (BLE-SPEC v1.2)" else "STOPPED"
        val qSize = svc.relayEngine.outboundQueueSize()
        statusView.text = "Status: $running | ID: ${svc.ownUserId.toHex()} | OutboundQ: $qSize"
        qrUriView.text = "Pair URI: ${svc.ownPairQrUri()}"

        val peers = svc.peerRegistry.snapshots()
        val blocked = svc.peerRegistry.blockedPeerIds()
        peersView.text = if (peers.isEmpty()) {
            "Nearby peers: (none yet)"
        } else {
            peers.joinToString("\n") { p ->
                val blkTag = if (blocked.contains(p.userId)) " [OBSTACLE]" else ""
                val pairTag = if (p.isPaired) " [PAIRED]" else ""
                "• ${p.displayName} (${p.userId.toHex()}) RSSI=${p.lastRssi} dBm$pairTag$blkTag"
            }
        }

        val msgs = svc.getMessagesSnapshot()
        messagesView.text = if (msgs.isEmpty()) {
            "Messages: (none)"
        } else {
            msgs.takeLast(12).joinToString("\n") { m ->
                val ack = m.deliveredTrace?.let { " [DELIVERED via $it]" } ?: ""
                "• [${m.hopTraceDisplay}] ${m.text}$ack"
            }
        }

        val bcasts = svc.getBroadcastsSnapshot()
        broadcastsView.text = if (bcasts.isEmpty()) {
            "Verified Broadcasts: (none)"
        } else {
            bcasts.takeLast(6).joinToString("\n") { b ->
                "• \u2713 ${b.organizerLabel} [${b.hopTraceDisplay}]: ${b.body}"
            }
        }

        logsView.text = svc.getLogsSnapshot().takeLast(25).joinToString("\n")
    }

    private fun buildUi(): ScrollView {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(24, 24, 24, 24)
        }

        val title = TextView(this).apply {
            text = "LinkUp — Offline BLE Transport (Airplane Mode)"
            textSize = 18f
            setTypeface(null, Typeface.BOLD)
        }
        root.addView(title)

        statusView = TextView(this).apply { text = "Binding BLE service..." }
        qrUriView = TextView(this).apply {
            textSize = 11f
            setTextIsSelectable(true)
        }
        root.addView(statusView)
        root.addView(qrUriView)

        val btnRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        btnRow.addView(Button(this).apply {
            text = "Start BLE"
            setOnClickListener { startBleService() }
        })
        btnRow.addView(Button(this).apply {
            text = "Stop BLE"
            setOnClickListener { bleService?.stopBleTransport() }
        })
        root.addView(btnRow)

        // Pair input (linkup://pair?... or 16-hex)
        pairInput = EditText(this).apply { hint = "Paste linkup://pair?... or linkup://org?..." }
        root.addView(pairInput)
        root.addView(Button(this).apply {
            text = "Import QR URI"
            setOnClickListener {
                val uri = pairInput.text.toString().trim()
                if (uri.isNotEmpty()) {
                    bleService?.importQrUri(uri)
                    pairInput.text.clear()
                }
            }
        })

        // Send MSG
        msgTargetInput = EditText(this).apply { hint = "Target friend user_id (16 hex)" }
        msgTextInput = EditText(this).apply { hint = "Message text (1..280 B)" }
        root.addView(msgTargetInput)
        root.addView(msgTextInput)
        root.addView(Button(this).apply {
            text = "Send Offline MSG (NEEDS_RECEIPT)"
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

        // Send Test Signed BCAST (demo key_id=1)
        bcastTextInput = EditText(this).apply { hint = "Organizer test alert (signed w/ key 1)" }
        root.addView(bcastTextInput)
        root.addView(Button(this).apply {
            text = "Broadcast Signed Alert (Test Key 1)"
            setOnClickListener {
                val text = bcastTextInput.text.toString().trim()
                if (text.isNotEmpty()) {
                    bleService?.sendTestOrganizerAlert(text)
                    bcastTextInput.text.clear()
                }
            }
        })

        // Demo Obstacle Filter (for 2m judging table A -> B -> C multi-hop proof)
        blockPeerInput = EditText(this).apply { hint = "Demo obstacle peer user_id (16 hex)" }
        root.addView(blockPeerInput)
        val blkRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        blkRow.addView(Button(this).apply {
            text = "Block Direct"
            setOnClickListener {
                runCatching { Bytes8.fromHex(blockPeerInput.text.toString().trim()) }.getOrNull()?.let {
                    bleService?.setDemoBlockedPeer(it, true)
                }
            }
        })
        blkRow.addView(Button(this).apply {
            text = "Unblock"
            setOnClickListener {
                runCatching { Bytes8.fromHex(blockPeerInput.text.toString().trim()) }.getOrNull()?.let {
                    bleService?.setDemoBlockedPeer(it, false)
                }
            }
        })
        root.addView(blkRow)

        peersView = TextView(this).apply { setPadding(0, 12, 0, 8) }
        messagesView = TextView(this).apply { setPadding(0, 8, 0, 8) }
        broadcastsView = TextView(this).apply { setPadding(0, 8, 0, 8) }
        logsView = TextView(this).apply {
            typeface = Typeface.MONOSPACE
            textSize = 10f
            setPadding(0, 8, 0, 8)
        }
        root.addView(peersView)
        root.addView(messagesView)
        root.addView(broadcastsView)
        root.addView(logsView)

        return ScrollView(this).apply { addView(root) }
    }

    companion object {
        private const val REQ_BLE_PERMS = 101
    }
}
