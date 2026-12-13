package org.linkup.app.uwbspike

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.EditText
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import org.linkup.app.BuildConfig
import org.linkup.app.ui.QrCodeRenderer
import org.linkup.app.ui.QrScanActivity
import org.linkup.app.ui.theme.LinkUpTheme
import java.security.SecureRandom

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`): **Settings > Developer > "Android to Android UWB spike"**.
 *
 * The Android half of `docs/ops/IOS-UWB-SPIKE.md`. Same rig, same three questions, so the iPhone
 * numbers have an Android counterpart: do two UWB phones range at all, does the OS hand us a
 * *direction* or only a distance, and does the screen stay honest when it does not.
 *
 * # The five things it refuses
 *
 * | Refusal (wire) | Why |
 * |---|---|
 * | **No LinkUp wire frame** | `RANGE 0x08` is parked (`UWB-FINDING` §3.2–§3.4). Nothing is built, no spec changes, and the session identifier never touches the protocol — only a camera and a human. |
 * | **No arrow without a measured direction** | [UwbSpikeFinding.declare] draws an arrow only from an OS-measured azimuth no older than [UwbSpikeFinding.DIRECTION_HOLD_SEC] (FIND-COMPASS `arrowExitSec`). Everything else is `look_around` + `· direction unknown`. |
 * | **No Apple token, ever** | An `NIDiscoveryToken` payload is refused **by name** inside [UwbSpikePayloadCodec], which is the only door: the cross-platform pair of `docs/ops/UWB-FIELD-TEST.md` §2 cannot reach a session or an arrow from here. |
 * | **No two-decimal product copy** | The raw metre figure exists on this screen labelled `Distance (raw)`, because a tape check needs it; the product-shaped [UwbSpikeFinding.label] stays `~3.2 m` / `Close by`. |
 * | **No release build** | This file lives in `src/debug/`, the manifest entry lives in `src/debug/AndroidManifest.xml`, and the only entry point is `DeveloperTools`, whose release stub is a no-op. `UwbSpikeReleaseRouteAbsentTest` proves it. |
 */
class UwbSpikeActivity : Activity() {

    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private val secureRandom = SecureRandom()
    private val ui = Handler(Looper.getMainLooper())

    private var ownSessionId: ByteArray = ByteArray(UwbSpikePayloadCodec.SESSION_ID_BYTES)
    private var peerSessionId: ByteArray? = null
    private var plan: UwbSpikeSessionPlan? = null
    @Volatile
    private var probe: UwbSpikeRanging.AvailabilityProbe? = null

    private var ranging: Job? = null
    private var running = false
    @Volatile
    private var lastSampleAtMillis: Long? = null

    @Volatile
    private var tally = UwbSpikeTally()

    private lateinit var availabilityCard: TextView
    private lateinit var verdictCard: TextView
    private lateinit var ownCodeCard: TextView
    private lateinit var ownCodeImage: ImageView
    private lateinit var peerCard: TextView
    private lateinit var peerInput: EditText
    private lateinit var readoutCard: TextView
    private lateinit var logCard: TextView
    private lateinit var startButton: Button
    private lateinit var permissionButton: Button

    private val logLines = ArrayDeque<String>()

    private val tick = object : Runnable {
        override fun run() {
            renderReadout()
            ui.postDelayed(this, TICK_MILLIS)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Belt and braces with the source set: a debug screen that somehow ran in a release build
        // closes instead of ranging.
        if (!BuildConfig.DEBUG) {
            finish()
            return
        }

        val dp = { value: Int -> (value * resources.displayMetrics.density).toInt() }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(LinkUpTheme.background)
            setPadding(dp(16), dp(8), dp(16), dp(16))
        }

        root.addView(heading("Android to Android UWB spike"))
        root.addView(
            body(
                "Debug build only. Two phones that both carry this build exchange a session code by QR, " +
                    "then range peer to peer. Nothing here is a LinkUp frame: the code travels by camera " +
                    "and by a human, never over the wire.",
            ),
        )

        root.addView(section("UwbManager / RangingManager availability"))
        availabilityCard = card(root)
        permissionButton = pill("Allow UWB ranging (UWB_RANGING)") { requestUwbPermission() }
        root.addView(permissionButton, rowParams(dp))

        root.addView(section("Contract verdict (core/uwb/uwb.mjs)"))
        verdictCard = card(root)

        root.addView(section("1. Show this code to the other phone"))
        ownCodeImage = ImageView(this)
        root.addView(ownCodeImage, LinearLayout.LayoutParams(dp(220), dp(220)).apply {
            gravity = Gravity.CENTER_HORIZONTAL
            topMargin = dp(6)
        })
        ownCodeCard = card(root)

        root.addView(section("2. Take the other phone's code"))
        peerInput = EditText(this).apply {
            hint = "linkup://uwb-spike?v=1&c=…&k=…"
            setHintTextColor(LinkUpTheme.textSecondary)
            setTextColor(LinkUpTheme.textPrimary)
            textSize = 12f
            typeface = Typeface.MONOSPACE
            setPadding(dp(12), dp(10), dp(12), dp(10))
            background = rounded(LinkUpTheme.surface1, 12)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { topMargin = dp(6) }
        }
        root.addView(peerInput)
        root.addView(pill("Scan peer code (existing QR scanner)", primary = true) { scanPeerCode() }, rowParams(dp))
        root.addView(pill("Use pasted code") { acceptPeerCode(peerInput.text.toString()) }, rowParams(dp))
        peerCard = card(root)

        root.addView(section("3. Range"))
        startButton = pill("Start ranging", primary = true) { if (running) stopRanging("stopped") else startRanging() }
        root.addView(startButton, rowParams(dp))
        readoutCard = card(root)
        readoutCard.typeface = Typeface.MONOSPACE

        root.addView(section("Log"))
        logCard = card(root)
        logCard.typeface = Typeface.MONOSPACE

        setContentView(ScrollView(this).apply {
            setBackgroundColor(LinkUpTheme.background)
            addView(root)
        })

        newOwnCode()
        renderAll()
        ui.postDelayed(tick, TICK_MILLIS)
        ui.post { probePlatform() }
    }

    override fun onResume() {
        super.onResume()
        ui.removeCallbacks(tick)
        ui.postDelayed(tick, TICK_MILLIS)
    }

    override fun onPause() {
        super.onPause()
        ui.removeCallbacks(tick)
        // Backgrounding stops the session by design (`docs/ops/UWB-FIELD-TEST.md` §1.3 step 10):
        // a UWB session that keeps running while the screen is gone measures nothing useful and
        // costs radio time on both phones.
        if (running) stopRanging("app backgrounded: stopping the session")
    }

    override fun onDestroy() {
        super.onDestroy()
        ui.removeCallbacksAndMessages(null)
        scope.cancel()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_QR_SCAN && resultCode == RESULT_OK) {
            acceptPeerCode(data?.getStringExtra(QrScanActivity.EXTRA_QR_URI).orEmpty())
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_UWB_PERMISSION) return
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        log("UWB_RANGING ${if (granted) "granted" else "denied"}")
        probePlatform()
    }

    // ---------------------------------------------------------------- out-of-band exchange

    private fun newOwnCode() {
        ownSessionId = ByteArray(UwbSpikePayloadCodec.SESSION_ID_BYTES).also(secureRandom::nextBytes)
        peerSessionId = null
        plan = null
        val uri = UwbSpikePayloadCodec.encode(ownSessionId)
        ownCodeImage.setImageBitmap(QrCodeRenderer.renderQrBitmap(uri, 440))
        ownCodeCard.text = buildString {
            append(uri)
            append("\n\nSession id ")
            append(ownSessionId.toHex())
            append("\nCode fingerprint k=")
            append(UwbSpikePayloadCodec.checksumHex(ownSessionId))
            append("\nCarrier ")
            append(ownSessionId.size)
            append(" B (parked RANGE cap ")
            append(UwbSpikePayloadCodec.RANGE_FRAME_CAP_BYTES)
            append(" B: ")
            append(if (UwbSpikePayloadCodec.fitsRangeFrame(ownSessionId)) "fits" else "would not fit")
            append(")")
        }
    }

    private fun scanPeerCode() {
        startActivityForResult(Intent(this, QrScanActivity::class.java), REQ_QR_SCAN)
    }

    private fun acceptPeerCode(raw: String) {
        when (val decoded = UwbSpikePayloadCodec.decode(raw)) {
            is UwbSpikePayloadCodec.SpikeDecodeResult.Refused -> {
                peerSessionId = null
                plan = null
                log("refused: ${decoded.reason.wire} (${decoded.detail})")
            }

            is UwbSpikePayloadCodec.SpikeDecodeResult.Decoded -> {
                peerSessionId = decoded.sessionId
                peerInput.setText(raw.trim())
                log("peer code accepted, k=${decoded.fingerprint}")
                when (val derived = UwbSpikeSessionPlanFactory.derive(ownSessionId, decoded.sessionId)) {
                    is UwbSpikeSessionPlanFactory.PlanResult.Refused -> {
                        plan = null
                        log("refused: ${derived.refusal.wire} (${derived.detail})")
                    }

                    is UwbSpikeSessionPlanFactory.PlanResult.Derived -> {
                        plan = derived.plan
                        log(
                            "plan: ${derived.plan.role.wire} session 0x" +
                                "%08x".format(derived.plan.sessionId) +
                                " own ${derived.plan.ownAddressHex} peer ${derived.plan.peerAddressHex}",
                        )
                    }
                }
            }
        }
        renderAll()
    }

    // ---------------------------------------------------------------- ranging

    private fun startRanging() {
        val activePlan = plan
        if (activePlan == null) {
            log("no peer plan: scan the other phone's code first")
            renderAll()
            return
        }
        val activeProbe = probe
        if (activeProbe == null) {
            log("availability not answered yet")
            renderAll()
            return
        }
        val gate = UwbSpikeGate.decide(activeProbe.capability, peerAsCapability(activeProbe), peerIsSelf = false)
        if (gate is UwbSpikeGate.GateDecision.SpikeRefused) {
            log("gate refused: ${gate.refusal.wire}")
            renderAll()
            return
        }
        val verdict = verdict(activeProbe)
        if (!verdict.useUwb) {
            log("contract says no: ${verdict.reason.wire}")
            renderAll()
            return
        }

        log("start: ${activePlan.role.wire} session 0x" + "%08x".format(activePlan.sessionId))
        running = true
        lastSampleAtMillis = null
        renderAll()
        ranging = scope.launch {
            try {
                UwbSpikeRanging(applicationContext).range(activePlan).collect { sample ->
                    val recordedAtMillis = sample.measuredAtNanos / 1_000_000L
                    synchronized(tallyLock) {
                        lastSample = sample
                        lastSampleAtMillis = recordedAtMillis
                        tally = tally.record(sample.distanceMeters, sample.directionDeg)
                    }
                }
                log("session ended")
            } catch (error: Throwable) {
                log("session error: ${error.javaClass.simpleName}: ${error.message}")
            } finally {
                running = false
                ui.post {
                    startButton.text = "Start ranging"
                    renderAll()
                }
            }
        }
    }

    private fun stopRanging(reason: String) {
        ranging?.cancel()
        ranging = null
        running = false
        lastSample = null
        lastSampleAtMillis = null
        startButton.text = "Start ranging"
        log(reason)
        renderReadout()
    }

    // ---------------------------------------------------------------- platform probe + verdict

    private fun probePlatform() {
        scope.launch {
            val result = runCatching { UwbSpikeRanging(applicationContext).probe() }
            ui.post {
                result.onSuccess {
                    probe = it
                    it.notes.forEach(::log)
                }.onFailure { log("probe failed: ${it.javaClass.simpleName}: ${it.message}") }
                renderAll()
            }
        }
    }

    /**
     * The peer's tuple. Android cannot put its capabilities in the payload without changing the
     * shared URI shape, so the spike states the assumption instead of hiding it: both phones run the
     * same debug build, so the peer is modelled as this phone. The screen prints that sentence.
     */
    private fun peerAsCapability(local: UwbSpikeRanging.AvailabilityProbe): UwbCapability = local.capability.copy()

    private fun verdict(local: UwbSpikeRanging.AvailabilityProbe): UwbVerdict = UwbSpikeContract.negotiate(
        local = local.capability,
        remote = peerAsCapability(local),
        radarOpen = true,
        appForeground = true,
        consent = true,
        // The QR exchange is the out-of-band authentication: a human read the other phone's code.
        authenticatedOob = peerSessionId != null,
    )

    // ---------------------------------------------------------------- rendering

    private fun renderAll() {
        renderAvailability()
        renderVerdict()
        renderPeer()
        renderReadout()
        renderLog()
        startButton.text = if (running) "Stop ranging" else "Start ranging"
        permissionButton.visibility =
            if (probe?.permission == "granted") View.GONE else View.VISIBLE
    }

    private fun renderAvailability() {
        val local = probe
        if (local == null) {
            availabilityCard.text = "asking UwbManager…"
            return
        }
        availabilityCard.text = buildString {
            append("android.hardware.uwb: ")
            append(if (local.hardwareFeature) "present" else "ABSENT")
            append("\nUwbManager.isAvailable(): ")
            append(local.managerAvailable?.toString() ?: "unknown (exception)")
            append("\nUWB_RANGING permission: ")
            append(local.permission)
            append("\nprecise distance supported: ")
            append(local.distanceSupported)
            append("\nazimuth (direction) supported: ")
            append(local.azimuthSupported)
            append("\nelevation supported: ")
            append(local.elevationSupported)
            append("\nCONFIG_UNICAST_DS_TWR supported: ")
            append(local.unicastSupported)
            append("\nchannels: ")
            append(if (local.supportedChannels.isEmpty()) "—" else local.supportedChannels.joinToString(","))
        }
    }

    private fun renderVerdict() {
        val local = probe
        if (local == null) {
            verdictCard.text = "no probe yet"
            return
        }
        val result = verdict(local)
        val gate = UwbSpikeGate.decide(local.capability, peerAsCapability(local), peerIsSelf = false)
        verdictCard.text = buildString {
            append("mode: ")
            append(result.mode.wire)
            append("\nreason: ")
            append(result.reason.wire)
            append("\nUWB.minAndroidApi: ")
            append(local.minAndroidApi)
            append("  ·  device API: ")
            append(local.sdkInt)
            append("\nmeasurements: distance=")
            append(result.distance)
            append(" direction=")
            append(result.direction)
            append("\ngate: ")
            append(
                when (gate) {
                    is UwbSpikeGate.GateDecision.SpikeRefused -> "refuse ${gate.refusal.wire}"
                    is UwbSpikeGate.GateDecision.Proceed -> "run · direction expected: ${gate.directionExpected}"
                },
            )
            append("\npeer tuple: assumed identical (same debug build)")
        }
    }

    private fun renderPeer() {
        val activePlan = plan
        val peer = peerSessionId
        peerCard.text = if (activePlan == null || peer == null) {
            "no peer code yet (own k=${UwbSpikePayloadCodec.checksumHex(ownSessionId)})"
        } else {
            buildString {
                append("peer k=")
                append(activePlan.peerFingerprint)
                append("\nrole: ")
                append(activePlan.role.wire)
                append("\nsessionId: 0x")
                append("%08x".format(activePlan.sessionId))
                append("\nown address: ")
                append(activePlan.ownAddressHex)
                append("\npeer address: ")
                append(activePlan.peerAddressHex)
            }
        }
    }

    private fun renderReadout() {
        val sample = lastSample
        val sampledAtMillis = lastSampleAtMillis
        val nowMillis = SystemClock.elapsedRealtime()
        val distance = sample?.distanceMeters
        val direction = sample?.directionDeg
        val reading = UwbSpikeFinding.declare(
            distanceMeters = distance,
            directionDeg = direction,
            directionSampledAtMillis = sampledAtMillis,
            nowMillis = nowMillis,
        )
        val ageSec = sampledAtMillis?.let { (nowMillis - it) / 1000.0 }
        readoutCard.text = buildString {
            append("phase: ")
            append(
                when {
                    running -> "running"
                    sample != null -> "idle · last sample held"
                    else -> "idle"
                },
            )
            append("\nDistance (raw): ")
            append(distance?.let { String.format("%.2f m", it.toDouble()) } ?: "—")
            append("\nDirection (measured): ")
            // The whole point of the rig: no number here unless the OS reported one.
            val measuredArrow = reading.arrowDeg
            append(
                if (reading.mode == UwbSpikeReading.SpikeMode.ARROW && measuredArrow != null) {
                    String.format("%.1f\u00B0", measuredArrow)
                } else {
                    "not reported"
                },
            )
            append("\narrow: ")
            append(if (reading.mode == UwbSpikeReading.SpikeMode.ARROW) "DRAWN" else "none")
            append("\nmode / reason: ")
            append(reading.mode.wire)
            append(" / ")
            append(reading.reason.wire)
            append("\nlabel: ")
            append(reading.label)
            append("\nhold: ")
            append(UwbSpikeFinding.DIRECTION_HOLD_SEC)
            append(" s (FIND-COMPASS arrowExitSec)")
            append("\nage: ")
            append(ageSec?.let { String.format("%.1f s", it) } ?: "—")
            append("\nsamples: ")
            append(tally.samples)
            append("\nSamples with a direction: ")
            append(tally.samplesWithDirection)
        }
    }

    private fun renderLog() {
        logCard.text = if (logLines.isEmpty()) "—" else logLines.joinToString("\n")
    }

    private fun log(line: String) {
        ui.post {
            val stamped = "%d %s".format(SystemClock.elapsedRealtime() / 1000L % 1000L, line)
            logLines.addLast(stamped)
            while (logLines.size > MAX_LOG_LINES) logLines.removeFirst()
            renderLog()
        }
    }

    // ---------------------------------------------------------------- permissions + view helpers

    private fun requestUwbPermission() {
        if (Build.VERSION.SDK_INT < UwbSpikeContract.MIN_ANDROID_API) {
            log("UWB_RANGING needs API ${UwbSpikeContract.MIN_ANDROID_API}+")
            return
        }
        requestPermissions(arrayOf(Manifest.permission.UWB_RANGING), REQ_UWB_PERMISSION)
    }

    private fun heading(text: String): TextView = TextView(this).apply {
        this.text = text
        setTextColor(LinkUpTheme.textPrimary)
        textSize = 20f
        setTypeface(null, Typeface.BOLD)
        setPadding(0, 0, 0, 6)
    }

    private fun section(title: String): TextView = TextView(this).apply {
        text = title
        setTextColor(LinkUpTheme.textSecondary)
        textSize = LinkUpTheme.SECTION_SP
        LinkUpTheme.styleHeading(this)
        setPadding(0, 14, 0, 6)
    }

    private fun body(text: String): TextView = TextView(this).apply {
        this.text = text
        setTextColor(LinkUpTheme.textSecondary)
        textSize = 12f
        setPadding(0, 0, 0, 4)
    }

    private fun card(parent: LinearLayout): TextView {
        val pad = { value: Int -> (value * resources.displayMetrics.density).toInt() }
        val view = TextView(this).apply {
            setTextColor(LinkUpTheme.textPrimary)
            textSize = 11f
            background = rounded(LinkUpTheme.surface1, 14)
            setPadding(pad(12), pad(10), pad(12), pad(10))
        }
        parent.addView(view, LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT,
        ).apply { topMargin = 6 })
        return view
    }

    private fun pill(label: String, primary: Boolean = false, onClick: () -> Unit): Button = Button(this).apply {
        text = label
        isAllCaps = false
        textSize = 13f
        setTypeface(null, Typeface.BOLD)
        background = LinkUpTheme.pill(
            this@UwbSpikeActivity,
            if (primary) LinkUpTheme.accent else LinkUpTheme.surface2,
            if (primary) null else LinkUpTheme.glassBorder,
        )
        setTextColor(if (primary) LinkUpTheme.onAccent else LinkUpTheme.accent)
        stateListAnimator = null
        minHeight = 42
        setOnClickListener { onClick() }
    }

    private fun rowParams(dp: (Int) -> Int) = LinearLayout.LayoutParams(
        LinearLayout.LayoutParams.MATCH_PARENT,
        LinearLayout.LayoutParams.WRAP_CONTENT,
    ).apply { topMargin = dp(6) }

    private fun rounded(color: Int, radiusDp: Int): GradientDrawable = GradientDrawable().apply {
        setColor(color)
        cornerRadius = (radiusDp * resources.displayMetrics.density)
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

    private val tallyLock = Any()

    @Volatile
    private var lastSample: UwbSpikeRanging.SpikeSample? = null

    private companion object {
        const val REQ_QR_SCAN = 401
        const val REQ_UWB_PERMISSION = 402
        const val TICK_MILLIS = 250L
        const val MAX_LOG_LINES = 14
    }
}
