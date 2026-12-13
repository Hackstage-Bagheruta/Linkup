package org.linkup.app.debug

import android.app.Activity
import android.app.AlertDialog
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.linkup.app.ble.LinkUpBleService
import org.linkup.app.ble.LinkUpLogFileProvider
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.protocol.Bytes8
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.roundToInt

/**
 * Debug-only Developer tools (compiled ONLY in `src/debug/` — completely absent from `assembleRelease`).
 * Houses Gate 2 Event Log (LOG-v1), HLL counter reset, obstacle filter, RFC 8032 test broadcasters,
 * Demo Key #1 shortcut, raw dBm / hex IDs / hop traces (docs/design/terminology.md §2).
 */
object DeveloperTools {
    const val IS_AVAILABLE: Boolean = true

    const val DEMO_TEST_SEED_HEX: String =
        "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"

    fun formatDebugOwnId(ownId: Bytes8): String? = "ID ${ownId.shortHex()}"

    fun formatDebugPeerMeta(peer: PeerSnapshot): String? =
        "Direct BLE \u00B7 ${peer.userId.shortHex()} \u00B7 ${peer.lastRssi} dBm"

    fun formatDebugHopTrace(trace: String?): String? = trace

    fun attachDemoKeyButton(
        activity: Activity,
        svc: LinkUpBleService,
        row: LinearLayout,
        onUnlocked: (String) -> Unit,
    ) {
        if (svc.hasOrganizerSigningKey() || !svc.hasDemoTestKey1()) return
        val dp = { v: Int -> (v * activity.resources.displayMetrics.density).roundToInt() }
        val btn = Button(activity).apply {
            text = "Demo test Key #1"
            isAllCaps = false
            textSize = 13f
            setTypeface(null, Typeface.BOLD)
            setTextColor(LinkUpTheme.accent)
            background = LinkUpTheme.pill(activity, LinkUpTheme.surface2, LinkUpTheme.glassBorder)
            stateListAnimator = null
            minHeight = dp(40)
            minimumHeight = dp(40)
            setPadding(dp(12), dp(6), dp(12), dp(6))
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(8)
            }
            setOnClickListener {
                val res = svc.unlockOrganizerSigningKey(DEMO_TEST_SEED_HEX)
                onUnlocked(res)
            }
        }
        row.addView(btn)
    }

    fun openDeveloperScreen(
        activity: Activity,
        svc: LinkUpBleService?,
        onRefresh: () -> Unit,
    ) {
        val dp = { v: Int -> (v * activity.resources.displayMetrics.density).roundToInt() }
        val canvasColor = LinkUpTheme.background
        val surface = LinkUpTheme.surface1
        val elevated = LinkUpTheme.surface2
        val textColor = LinkUpTheme.textPrimary
        val secondary = LinkUpTheme.textSecondary
        val accent = LinkUpTheme.accent
        val red = LinkUpTheme.alert

        fun rounded(color: Int, radiusDp: Int = 14): GradientDrawable = GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

        fun section(title: String): TextView = TextView(activity).apply {
            text = title
            setTextColor(secondary)
            textSize = LinkUpTheme.SECTION_SP
            LinkUpTheme.styleHeading(this)
            setPadding(dp(4), dp(14), dp(4), dp(6))
        }

        fun edit(hintText: String): EditText = EditText(activity).apply {
            hint = hintText
            setHintTextColor(secondary)
            setTextColor(textColor)
            textSize = 14f
            background = rounded(surface, 12)
            setPadding(dp(12), dp(10), dp(12), dp(10))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(8) }
        }

        fun pill(label: String, primary: Boolean = false, customBg: Int? = null, onClick: () -> Unit): Button =
            Button(activity).apply {
                text = label
                isAllCaps = false
                textSize = 14f
                setTypeface(null, Typeface.BOLD)
                val bg = customBg ?: if (primary) accent else elevated
                val fg = when {
                    customBg != null -> Color.WHITE
                    primary -> LinkUpTheme.onAccent
                    else -> accent
                }
                background = LinkUpTheme.pill(activity, bg, if (primary || customBg != null) null else LinkUpTheme.glassBorder)
                setTextColor(fg)
                stateListAnimator = null
                minHeight = dp(42)
                minimumHeight = dp(42)
                setPadding(dp(14), dp(8), dp(14), dp(8))
                setOnClickListener { onClick() }
            }

        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(canvasColor)
            setPadding(dp(16), dp(8), dp(16), dp(16))
        }

        val (lineCount, sizeBytes) = svc?.logV1Summary() ?: (0 to 0L)
        val kb = ((sizeBytes + 1023L) / 1024L).coerceAtLeast(0L)
        val devId = svc?.ownUserId?.toHex() ?: "\u2014"

        root.addView(section("Gate 2 Event Log (LOG-v1)"))
        val statsCard = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        statsCard.addView(TextView(activity).apply {
            text = "Device ID: $devId\nEvents: $lineCount \u00B7 $kb KB / 5 MB ring\nBLE running: ${svc?.isTransportRunning == true}"
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
        })
        root.addView(statsCard)

        val feedback = TextView(activity).apply {
            setTextColor(accent)
            textSize = 12f
            visibility = View.GONE
            setPadding(dp(4), dp(8), dp(4), 0)
        }

        root.addView(pill("Export log (.jsonl)", primary = true) {
            val s = svc ?: return@pill
            activity.startActivity(LinkUpLogFileProvider.buildExportIntent(activity, s.ownUserId.shortHex()))
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) }
        })

        root.addView(pill("Clear log") {
            svc?.clearEventLog()
            feedback.text = "Event log cleared."
            feedback.visibility = View.VISIBLE
            onRefresh()
        }.apply {
            setTextColor(red)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(6) }
        })

        root.addView(feedback)

        root.addView(section("CAL-4 Calibration Log (cal-v1.jsonl)"))
        val (calLines, calBytes) = svc?.calibrationLogSummary() ?: (0 to 0L)
        val calKb = ((calBytes + 1023L) / 1024L).coerceAtLeast(0L)
        val calCard = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            background = rounded(surface, 14)
            setPadding(dp(14), dp(12), dp(14), dp(12))
        }
        calCard.addView(TextView(activity).apply {
            text = "Windows: $calLines \u00B7 $calKb KB / 5 MB (append-only)\n" +
                "One line per finished 15 s bucket \u2014 feed it to tools/calibrate.py."
            setTextColor(secondary)
            typeface = Typeface.MONOSPACE
            textSize = 11f
        })
        root.addView(calCard)

        root.addView(pill("Export calibration log (.jsonl)", primary = true) {
            val s = svc ?: return@pill
            activity.startActivity(
                LinkUpLogFileProvider.buildCalibrationExportIntent(activity, s.ownUserId.shortHex()),
            )
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(10) }
        })

        root.addView(pill("Clear calibration log") {
            svc?.clearCalibrationLog()
            feedback.text = "Calibration log cleared."
            feedback.visibility = View.VISIBLE
            onRefresh()
        }.apply {
            setTextColor(red)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(6) }
        })

        root.addView(section("Demo & Diagnostic Tools"))
        root.addView(pill("Reset Passive HLL Counter") {
            svc?.resetPassiveCrowdCounter()
            feedback.text = "Passive HLL counter reset."
            feedback.visibility = View.VISIBLE
            onRefresh()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        })

        val blockInput = edit("Obstacle filter: peer user_id (16 hex)")
        root.addView(blockInput)
        val blkRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        }
        blkRow.addView(pill("Block Direct") {
            runCatching { Bytes8.fromHex(blockInput.text.toString().trim()) }.getOrNull()?.let {
                svc?.setDemoBlockedPeer(it, true)
                feedback.text = "Blocked direct RX from ${it.shortHex()}"
                feedback.visibility = View.VISIBLE
                onRefresh()
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        })
        blkRow.addView(pill("Unblock") {
            runCatching { Bytes8.fromHex(blockInput.text.toString().trim()) }.getOrNull()?.let {
                svc?.setDemoBlockedPeer(it, false)
                feedback.text = "Unblocked ${it.shortHex()}"
                feedback.visibility = View.VISIBLE
                onRefresh()
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        })
        root.addView(blkRow)

        root.addView(section("Test Organizer Broadcasts (RFC 8032 Key 1)"))
        val bcastInput = edit("Organizer alert text (1..200 B)")
        root.addView(bcastInput)
        root.addView(pill("Sign & Broadcast Alert", primary = true, customBg = red) {
            val txt = bcastInput.text.toString().trim()
            if (txt.isNotEmpty()) {
                svc?.sendTestOrganizerAlert(txt, DEMO_TEST_SEED_HEX)
                bcastInput.text.clear()
                feedback.text = "Signed alert queued (Ed25519 Key #1)."
                feedback.visibility = View.VISIBLE
                onRefresh()
            }
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        })

        val stageInput = edit("Stage name (e.g. Main Stage)")
        val actInput = edit("Current act (e.g. Midnight Pulse)")
        root.addView(stageInput)
        root.addView(actInput)
        root.addView(pill("Sign & Broadcast Stage Update", primary = true) {
            val st = stageInput.text.toString().trim().ifBlank { "Main Stage" }
            val act = actInput.text.toString().trim().ifBlank { "Live Set" }
            svc?.sendTestStageUpdate(st, act, queueMin = 8, crowd = 3, seedHex = DEMO_TEST_SEED_HEX)
            actInput.text.clear()
            feedback.text = "Signed STAGE_UPDATE queued for $st."
            feedback.visibility = View.VISIBLE
            onRefresh()
        }.apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { bottomMargin = dp(10) }
        })

        root.addView(section("Recent Transport Events"))
        val logsText = svc?.getLogsSnapshot()?.takeLast(30)?.joinToString("\n").orEmpty()
            .ifBlank { "No transport events yet." }
        root.addView(TextView(activity).apply {
            text = logsText
            typeface = Typeface.MONOSPACE
            textSize = 10f
            setTextColor(secondary)
            background = rounded(surface, 12)
            setPadding(dp(10), dp(10), dp(10), dp(10))
        })

        val scroll = ScrollView(activity).apply {
            setBackgroundColor(canvasColor)
            addView(root)
        }
        AlertDialog.Builder(activity, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle("Developer")
            .setView(scroll)
            .setPositiveButton("Done", null)
            .show()
    }
}
