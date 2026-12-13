package org.linkup.app.radar

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import org.linkup.app.BuildConfig
import org.linkup.app.ui.QrCodeRenderer
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * DEBUG-ONLY screen "UWB spike: exchange token" (task 70c69146).
 *
 * Two phones that both carry this debug build exchange a token as ordinary text (QR or a pasted chat
 * message), then start the merged [PrecisionRanging] adapter with the session that token describes.
 * That makes a real UWB pair measurable in the field today, without the parked RANGE 0x08 wire change
 * and without approving any spec change.
 *
 * The screen states a capability instead of an error whenever it cannot range: no UWB radio, an older
 * Android, a missing permission, a missing peer token, or a cross-platform peer all keep Bluetooth
 * warmth and print "direction unknown" - they never show an arrow.
 *
 * Reachable from Developer tools ("UWB spike: exchange token"). Absent from release builds.
 */
class UwbSpikeActivity : Activity() {
    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private val foreground = MutableStateFlow(false)

    private lateinit var status: TextView
    private lateinit var tokenText: TextView
    private lateinit var qrView: ImageView
    private lateinit var qrPlate: LinearLayout
    private lateinit var peerField: EditText
    private lateinit var startButton: Button
    private lateinit var permissionButton: Button
    private lateinit var readout: TextView

    private var ownToken: UwbSpikeToken? = null
    private var ranging: Job? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val dp = { v: Int -> (v * resources.displayMetrics.density).toInt() }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(LinkUpTheme.background)
            setPadding(dp(16), dp(16), dp(16), dp(16))
        }

        root.addView(heading("UWB spike: exchange token"))
        root.addView(
            body(
                "Debug build only. Both phones show a token; each one takes the other's. " +
                    "The token is plain text: scan the QR or paste it into an ordinary chat message. " +
                    "Nothing here is a LinkUp wire frame.",
            ),
        )

        status = body("").apply {
            setTextColor(LinkUpTheme.accent)
            setPadding(0, dp(10), 0, dp(6))
            visibility = View.GONE
        }
        root.addView(status)

        qrPlate = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = rounded(LinkUpTheme.surface1, dp(14))
            setPadding(dp(12), dp(12), dp(12), dp(12))
            visibility = View.GONE
        }
        qrView = ImageView(this)
        qrPlate.addView(
            qrView,
            LinearLayout.LayoutParams(dp(240), dp(240)),
        )
        tokenText = body("").apply {
            typeface = Typeface.MONOSPACE
            setTextIsSelectable(true)
            setPadding(0, dp(8), 0, 0)
        }
        qrPlate.addView(tokenText)
        qrPlate.addView(
            button("Copy my token") {
                val token = ownToken ?: return@button
                val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                clipboard.setPrimaryClip(ClipData.newPlainText("LinkUp UWB spike token", UwbSpikeTokenCodec.encode(token)))
                Toast.makeText(this, "Token copied: paste it in a chat message", Toast.LENGTH_SHORT).show()
            }.apply { setPadding(0, dp(6), 0, 0) },
        )
        root.addView(qrPlate)

        permissionButton = button("Allow Nearby device ranging (UWB_RANGING)") {
            requestPermissions(arrayOf(Manifest.permission.UWB_RANGING), PERMISSION_REQUEST)
        }.apply { visibility = View.GONE }
        root.addView(permissionButton)

        root.addView(separator())
        root.addView(heading("Other phone's token"))
        peerField = EditText(this).apply {
            hint = "linkup-uwb-spike:v1:..."
            setTextColor(LinkUpTheme.textPrimary)
            setHintTextColor(LinkUpTheme.textSecondary)
            textSize = 12f
            typeface = Typeface.MONOSPACE
            setSingleLine(false)
            minLines = 2
        }
        root.addView(peerField)

        startButton = button("Start ranging") { startRanging() }
        root.addView(startButton)
        root.addView(button("Stop") { stopRanging() })

        root.addView(separator())
        readout = body(UwbSpikePresentation.DISTANCE_UNKNOWN + " · " + UwbSpikePresentation.DIRECTION_UNKNOWN)
        readout.setTextColor(LinkUpTheme.textPrimary)
        readout.textSize = 18f
        root.addView(readout)

        setContentView(ScrollView(this).apply { addView(root) })
        refreshCapability()
    }

    override fun onResume() {
        super.onResume()
        foreground.value = true
        refreshCapability()
    }

    override fun onPause() {
        foreground.value = false
        super.onPause()
    }

    override fun onDestroy() {
        stopRanging()
        scope.cancel()
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PERMISSION_REQUEST) refreshCapability()
    }

    /**
     * Everything the screen can honestly say before the radio answers. A refusal is a capability
     * statement: it names what this phone can still do (Bluetooth warmth) and offers no arrow.
     */
    private fun refreshCapability() {
        val gate = UwbSpikeEntry.gate(
            debugBuild = BuildConfig.DEBUG,
            sdkInt = Build.VERSION.SDK_INT,
            hasUwbFeature = packageManager.hasSystemFeature(PackageManager.FEATURE_UWB),
            hasPermission = checkSelfPermission(Manifest.permission.UWB_RANGING) == PackageManager.PERMISSION_GRANTED,
        )
        permissionButton.visibility = if (gate == UwbSpikeGate.PermissionMissing) View.VISIBLE else View.GONE
        startButton.isEnabled = gate == UwbSpikeGate.Available
        if (gate != UwbSpikeGate.Available) {
            status.text = UwbSpikeEntry.refusalText(gate)
            status.visibility = View.VISIBLE
            qrPlate.visibility = View.GONE
            renderReadout(
                UwbSpikeReadout(
                    UwbSpikePresentation.DISTANCE_UNKNOWN,
                    UwbSpikePresentation.DIRECTION_UNKNOWN,
                    null,
                    null,
                ),
            )
            return
        }
        if (ownToken != null) return
        scope.launch {
            val token = runCatching { UwbSpikeLocalScope.read(this@UwbSpikeActivity) }
            runOnUiThread {
                token.onSuccess { read ->
                    ownToken = read
                    val encoded = UwbSpikeTokenCodec.encode(read)
                    tokenText.text = encoded
                    qrView.setImageBitmap(qrBitmap(encoded))
                    qrPlate.visibility = View.VISIBLE
                    status.visibility = View.GONE
                }.onFailure { failure ->
                    // The radio answered with a capability limit rather than an error code.
                    status.text = "UWB radio gave no session: ${failure.message ?: "unavailable"}. " +
                        "Distance and direction stay on Bluetooth warmth."
                    status.visibility = View.VISIBLE
                    qrPlate.visibility = View.GONE
                }
            }
        }
    }

    private fun startRanging() {
        val own = ownToken ?: return
        val peer = UwbSpikeTokenCodec.decode(peerField.text.toString())
        if (peer == null) {
            status.text = "That is not a LinkUp UWB spike token: paste or scan the whole line."
            status.visibility = View.VISIBLE
            return
        }
        val exchange = UwbSpikeExchange(own, peer, SystemClock::elapsedRealtimeNanos)
        val plan = when (val resolution = exchange.resolution) {
            is UwbSpikeResolution.Refused -> {
                status.text = UwbSpikePresentation.refusalText(resolution.reason)
                status.visibility = View.VISIBLE
                renderReadout(
                    UwbSpikeReadout(
                        UwbSpikePresentation.DISTANCE_UNKNOWN,
                        UwbSpikePresentation.DIRECTION_UNKNOWN,
                        null,
                        resolution.reason,
                    ),
                )
                return
            }

            is UwbSpikeResolution.Ready -> resolution.plan
        }
        status.text = "Ranging as ${if (plan.role == UwbRole.Controller) "controller" else "controlee"} " +
            "against ${plan.session.peer.pairedIdentity}."
        status.visibility = View.VISIBLE
        stopRanging()
        ranging = scope.launch {
            androidPrecisionRanging(
                this@UwbSpikeActivity,
                deviceValidationApproved = true,
                exchange = exchange,
            ).run(plan.session.peer, plan.role, foreground) { sample ->
                val presented = UwbSpikePresentation.readout(
                    sample?.distanceMeters,
                    sample?.deviceAzimuthDegrees,
                    plan.peerPlatform,
                )
                runOnUiThread { renderReadout(presented) }
            }
        }
    }

    private fun stopRanging() {
        ranging?.cancel()
        ranging = null
        if (::readout.isInitialized) {
            renderReadout(
                UwbSpikeReadout(
                    UwbSpikePresentation.DISTANCE_UNKNOWN,
                    UwbSpikePresentation.DIRECTION_UNKNOWN,
                    null,
                    null,
                ),
            )
        }
    }

    private fun renderReadout(value: UwbSpikeReadout) {
        readout.text = value.distanceText + " · " + value.directionText
    }

    private fun qrBitmap(content: String): Bitmap = runCatching {
        QrCodeRenderer.renderQrBitmap(content, 480)
    }.getOrElse {
        // A QR that cannot be drawn is not a reason to fail the screen: the text form still works.
        Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)
    }

    private fun heading(text: String) = TextView(this).apply {
        this.text = text
        setTextColor(LinkUpTheme.textPrimary)
        textSize = 16f
        typeface = Typeface.DEFAULT_BOLD
        setPadding(0, 12, 0, 6)
    }

    private fun body(text: String) = TextView(this).apply {
        this.text = text
        setTextColor(LinkUpTheme.textSecondary)
        textSize = 13f
    }

    private fun button(label: String, onClick: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        textSize = 14f
        setTextColor(LinkUpTheme.accent)
        stateListAnimator = null
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = 8 }
        setOnClickListener { onClick() }
    }

    private fun separator() = View(this).apply {
        layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            1,
        ).apply { topMargin = 16; bottomMargin = 4 }
        setBackgroundColor(LinkUpTheme.glassBorder)
    }

    private fun rounded(color: Int, radiusPx: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = radiusPx.toFloat()
    }

    private companion object {
        const val PERMISSION_REQUEST = 4201
    }
}
