package org.linkup.app.ui

import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.view.View
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.signal.CompassGate
import org.linkup.app.signal.CompassMath
import org.linkup.app.signal.ProximityBucket
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin

/**
 * Friend Proximity Radar view driven by Kalman-smoothed RSSI distances (Q=0.125, R=4.0)
 * and CompassGate (halfWindowDeg=22.5, hysteresis=3.0).
 * Displays paired friends only (TEST_MATRIX F2-06).
 */
class RadarCanvasView(context: Context) : View(context) {
    private val compassGate = CompassGate()
    private var headingDeg: Double = 0.0
    private var pairedPeers: List<PeerSnapshot> = emptyList()
    private var selectedPeerIdx: Int = 0

    private val density = resources.displayMetrics.density
    private val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    private val accent = Color.parseColor(if (night) "#0A84FF" else "#007AFF")
    private val labelColor = Color.parseColor(if (night) "#EBEBF5" else "#3C3C43")
    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = density
        color = (accent and 0xFFFFFF) or 0x48000000
    }
    private val conePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(55, 56, 189, 248)
    }
    private val coneInGatePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(80, 34, 197, 94)
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = labelColor
        textSize = 9f * density
        textAlign = Paint.Align.CENTER
    }
    private val blipPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val blipTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = labelColor
        textSize = 11f * density
        textAlign = Paint.Align.CENTER
    }
    private val selfPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = accent
        style = Paint.Style.FILL
    }
    private val oval = RectF()

    fun updateRadar(headingDeg: Double, pairedFriends: List<PeerSnapshot>) {
        this.headingDeg = CompassMath.normalizeAngleDeg(headingDeg)
        this.pairedPeers = pairedFriends
        if (selectedPeerIdx >= pairedPeers.size) selectedPeerIdx = 0
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val size = min(w, (300 * density).toInt())
        setMeasuredDimension(w, resolveSize(size, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        val cx = w / 2f
        val cy = h / 2f
        val maxR = min(cx, cy) - 21f * density
        if (maxR <= 20f) return

        // Evaluate compass gate for primary paired friend (if any)
        val primary = pairedPeers.getOrNull(selectedPeerIdx)
        val gateEval = primary?.let { compassGate.evaluate(headingDeg, it.bearingDeg) }

        // Forward +/- 22.5 deg bearing cone (centered at top = -90 deg in Android Canvas coords)
        oval.set(cx - maxR, cy - maxR, cx + maxR, cy + maxR)
        val sweep = (compassGate.config.halfWindowDeg * 2.0).toFloat()
        val startAngle = -90f - sweep / 2f
        canvas.drawArc(
            oval,
            startAngle,
            sweep,
            true,
            if (gateEval?.inGate == true) coneInGatePaint else conePaint,
        )

        // Concentric distance rings: IMMEDIATE (2m), NEAR (10m), FAR (30m)
        val rings = listOf(0.30f to "2m", 0.65f to "10m", 1.0f to "30m")
        for ((frac, tag) in rings) {
            val r = maxR * frac
            canvas.drawCircle(cx, cy, r, ringPaint)
            canvas.drawText(tag, cx, cy - r + 11f * density, labelPaint)
        }

        // Crosshairs
        canvas.drawLine(cx - maxR, cy, cx + maxR, cy, ringPaint)
        canvas.drawLine(cx, cy - maxR, cx, cy + maxR, ringPaint)

        // Center self dot
        canvas.drawCircle(cx, cy, 6f * density, selfPaint)

        // Plot paired friend blips using Kalman-filtered distance & relative compass angle
        for (peer in pairedPeers) {
            val normDist = when (peer.proximity) {
                ProximityBucket.IMMEDIATE -> (peer.distanceM / 2.0).coerceIn(0.15, 1.0) * 0.30
                ProximityBucket.NEAR -> 0.30 + ((peer.distanceM - 2.0) / 8.0).coerceIn(0.0, 1.0) * 0.35
                ProximityBucket.FAR -> 0.65 + ((peer.distanceM - 10.0) / 20.0).coerceIn(0.0, 1.0) * 0.35
                ProximityBucket.OUT_OF_RANGE -> 0.98
            }
            val relDeg = CompassMath.shortestSignedAngleDiffDeg(headingDeg, peer.bearingDeg)
            val rad = Math.toRadians(relDeg - 90.0)
            val px = cx + (maxR * normDist * cos(rad)).toFloat()
            val py = cy + (maxR * normDist * sin(rad)).toFloat()

            val inCone = CompassMath.isWithinBearingWindow(headingDeg, peer.bearingDeg).inGate
            blipPaint.color = when {
                inCone -> Color.parseColor("#22C55E")
                peer.proximity == ProximityBucket.IMMEDIATE -> Color.parseColor("#F59E0B")
                else -> Color.parseColor("#38BDF8")
            }
            canvas.drawCircle(px, py, 5.5f * density, blipPaint)
            val distLabel = "%.1fm %s".format(peer.distanceM, peer.proximity.name)
            canvas.drawText("${peer.displayName} ($distLabel)", px, py - 8f * density, blipTextPaint)
        }

        // Top heading / cone status pill
        val gateText = when {
            primary == null -> "${headingDeg.toInt()}\u00B0"
            gateEval?.inGate == true -> "HDG ${headingDeg.toInt()}\u00B0 · IN CONE (${primary.displayName} ${"%.1f".format(primary.distanceM)}m)"
            else -> "HDG ${headingDeg.toInt()}\u00B0 · Turn ${"%.0f".format(gateEval?.signedErrorDeg ?: 0.0)}\u00B0 toward ${primary.displayName}"
        }
        canvas.drawText(gateText, cx, h - 7f * density, blipTextPaint)
    }
}
