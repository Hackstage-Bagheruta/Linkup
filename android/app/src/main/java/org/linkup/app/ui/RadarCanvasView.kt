package org.linkup.app.ui

import android.content.Context
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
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
 * Visual layout matches iOS RadarView (docs/ui-ref/ios/radar.png):
 * 3 concentric circles (5m/12m/25m), rotating compass crosshairs (red N, secondary S/E/W),
 * center accent dot with white border, green paired / orange unpaired blips.
 */
class RadarCanvasView(context: Context) : View(context) {
    private val compassGate = CompassGate()
    private var headingDeg: Double = 0.0
    private var pairedPeers: List<PeerSnapshot> = emptyList()
    private var selectedPeerIdx: Int = 0

    private val density = resources.displayMetrics.density
    private val night =
        (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    private val accent = Color.parseColor(if (night) "#0A84FF" else "#007AFF")
    private val green = Color.parseColor(if (night) "#30D158" else "#34C759")
    private val orange = Color.parseColor(if (night) "#FF9F0A" else "#FF9500")
    private val red = Color.parseColor(if (night) "#FF453A" else "#FF3B30")
    private val secondary = Color.parseColor(if (night) "#98989F" else "#6C6C70")
    private val primaryText = if (night) Color.WHITE else Color.BLACK

    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = (accent and 0x00FFFFFF) or 0x48000000
    }
    private val axisPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = (accent and 0x00FFFFFF) or 0x26000000
    }
    private val conePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = (accent and 0x00FFFFFF) or 0x1E000000
    }
    private val coneInGatePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = (green and 0x00FFFFFF) or 0x33000000
    }
    private val ringLabelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = secondary
        typeface = Typeface.MONOSPACE
        textSize = 9f * density
        textAlign = Paint.Align.CENTER
    }
    private val cardinalPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = secondary
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 11f * density
        textAlign = Paint.Align.CENTER
    }
    private val northPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = red
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 11f * density
        textAlign = Paint.Align.CENTER
    }
    private val blipPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val blipStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        color = Color.WHITE
        strokeWidth = 1.6f * density
    }
    private val pillBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = if (night) Color.argb(210, 44, 44, 46) else Color.argb(225, 255, 255, 255)
    }
    private val blipTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = primaryText
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 10f * density
        textAlign = Paint.Align.CENTER
    }
    private val selfPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = accent
        style = Paint.Style.FILL
    }
    private val selfStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
    }
    private val oval = RectF()
    private val pillRect = RectF()

    fun updateRadar(headingDeg: Double, pairedFriends: List<PeerSnapshot>) {
        this.headingDeg = CompassMath.normalizeAngleDeg(headingDeg)
        this.pairedPeers = pairedFriends
        if (selectedPeerIdx >= pairedPeers.size) selectedPeerIdx = 0
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val maxHeight = (300 * density).toInt()
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val size = if (w > 0) min(w, maxHeight) else maxHeight
        val resolvedW = if (w > 0) w else size
        setMeasuredDimension(resolvedW, resolveSize(size, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        val cx = w / 2f
        val cy = h / 2f
        val maxR = min(cx, cy) - 18f * density
        if (maxR <= 20f) return

        // Evaluate compass gate for primary paired friend (if any)
        val primary = pairedPeers.getOrNull(selectedPeerIdx)
        val gateEval = primary?.let { compassGate.evaluate(headingDeg, it.bearingDeg) }

        // Forward +/- 22.5 deg bearing cone (only highlighted when paired peers exist)
        if (primary != null) {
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
        }

        // Rotating compass crosshairs + N/E/S/W labels (rotated by -headingDeg, matching iOS radar.png)
        canvas.save()
        canvas.rotate(-headingDeg.toFloat(), cx, cy)
        canvas.drawLine(cx - maxR, cy, cx + maxR, cy, axisPaint)
        canvas.drawLine(cx, cy - maxR, cx, cy + maxR, axisPaint)

        val cardOffset = maxR - 10f * density
        val fm = northPaint.fontMetrics
        val textCenterOffset = -(fm.ascent + fm.descent) / 2f
        canvas.drawText("N", cx, cy - cardOffset + textCenterOffset, northPaint)
        canvas.drawText("S", cx, cy + cardOffset + textCenterOffset, cardinalPaint)
        canvas.drawText("E", cx + cardOffset, cy + textCenterOffset, cardinalPaint)
        canvas.drawText("W", cx - cardOffset, cy + textCenterOffset, cardinalPaint)
        canvas.restore()

        // 3 concentric distance rings: 5m (0.33), 12m (0.66), 25m (1.0) matching iOS radar.png
        val rings = listOf(0.33f to "5m", 0.66f to "12m", 1.0f to "25m")
        for ((frac, tag) in rings) {
            val r = maxR * frac
            canvas.drawCircle(cx, cy, r, ringPaint)
            canvas.drawText(tag, cx, cy - r + 11f * density, ringLabelPaint)
        }

        // Center self dot (12dp accent circle + 2dp white border, matching iOS radar.png)
        canvas.drawCircle(cx, cy, 6f * density, selfPaint)
        canvas.drawCircle(cx, cy, 6f * density, selfStrokePaint)

        // Plot paired friend blips using Kalman-filtered distance & relative compass angle (max 25m)
        for (peer in pairedPeers) {
            val normDist = (peer.distanceM / 25.0).coerceIn(0.12, 0.94)
            val relDeg = CompassMath.shortestSignedAngleDiffDeg(headingDeg, peer.bearingDeg)
            val rad = Math.toRadians(relDeg - 90.0)
            val px = cx + (maxR * normDist * cos(rad)).toFloat()
            val py = cy + (maxR * normDist * sin(rad)).toFloat()

            blipPaint.color = if (peer.isPaired) green else orange
            canvas.drawCircle(px, py, 5.5f * density, blipPaint)
            canvas.drawCircle(px, py, 5.5f * density, blipStrokePaint)

            val label = "${peer.displayName} ${"%.1f".format(peer.distanceM)}m"
            val tw = blipTextPaint.measureText(label)
            val padH = 6f * density
            val padV = 3f * density
            val bfm = blipTextPaint.fontMetrics
            val th = bfm.descent - bfm.ascent
            val pillTop = py - 9f * density - th - padV * 2f
            pillRect.set(px - tw / 2f - padH, pillTop, px + tw / 2f + padH, pillTop + th + padV * 2f)
            canvas.drawRoundRect(pillRect, pillRect.height() / 2f, pillRect.height() / 2f, pillBgPaint)
            canvas.drawText(label, px, pillRect.centerY() - (bfm.ascent + bfm.descent) / 2f, blipTextPaint)
        }
    }
}
