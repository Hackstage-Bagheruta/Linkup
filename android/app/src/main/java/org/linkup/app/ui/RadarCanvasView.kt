package org.linkup.app.ui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.view.MotionEvent
import android.view.View
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.signal.CompassAccuracy
import org.linkup.app.signal.CompassGate
import org.linkup.app.signal.CompassMath
import org.linkup.app.signal.ProximityBucket
import org.linkup.app.signal.RadarHeading
import org.linkup.app.signal.RssiBandClassifier
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.sin

/**
 * Friend Proximity Radar view driven by Kalman-smoothed RSSI distances (Q=0.125, R=4.0)
 * and CompassGate (halfWindowDeg=22.5, hysteresis=3.0).
 * Visual layout matches iOS RadarView (docs/ui-ref/ios/radar.png):
 * 3 concentric circles (5m/12m/25m), rotating compass crosshairs (red N, secondary S/E/W),
 * center accent dot with white border, green paired / orange unpaired blips.
 *
 * RADAR-1: the "Me" cone is drawn from the compass with a width based on sensor accuracy,
 * and a friend's bearing is drawn ONLY when it is reliable (UWB, or GPS with both
 * accuracies much smaller than the distance). Unknown-direction friends get a distance
 * ring + "Direction unknown" label instead of an invented azimuth.
 */
class RadarCanvasView(context: Context) : View(context) {
    private val compassGate = CompassGate()
    private var headingDeg: Double = 0.0
    private var headingAccuracy: Int = CompassAccuracy.MEDIUM
    private var headingUp: Boolean = true
    private var pairedPeers: List<PeerSnapshot> = emptyList()
    private var selectedPeerIdx: Int = 0

    /** RADAR-1b: tapping a dot opens the same friend screen as the list row. */
    var onPeerTap: ((PeerSnapshot) -> Unit)? = null

    private data class HitTarget(val peer: PeerSnapshot, val x: Float, val y: Float)
    private val hitTargets = mutableListOf<HitTarget>()
    private var pressedPeerId: String? = null

    private val density = resources.displayMetrics.density
    // Colors from REDESIGN-2 theme tokens (LinkUpTheme / docs/design/tokens.md):
    // green radar scope + self dot, violet paired friend blips, muted secondary unpaired phones.
    private val night = LinkUpTheme.IS_DARK
    private val accent = LinkUpTheme.accent
    private val green = LinkUpTheme.accent
    private val violet = LinkUpTheme.violet
    private val orange = LinkUpTheme.textSecondary
    private val red = LinkUpTheme.alert
    private val secondary = LinkUpTheme.textSecondary
    private val primaryText = LinkUpTheme.textPrimary

    private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = (accent and 0x00FFFFFF) or 0x48000000
    }
    private val unknownRingPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.2f * density
        color = (violet and 0x00FFFFFF) or 0x66000000
        pathEffect = DashPathEffect(floatArrayOf(7f * density, 5f * density), 0f)
    }
    /** r5 (#4682): translucent wedge that shows "approximate direction" for GPS/NET blips. */
    private val wedgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = (violet and 0x00FFFFFF) or 0x2E000000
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
    private val unknownFooterPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = secondary
        textSize = 9.5f * density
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
    private val selfArrow = Path()

    fun updateRadar(
        headingDeg: Double,
        pairedFriends: List<PeerSnapshot>,
        headingAccuracy: Int = CompassAccuracy.MEDIUM,
        headingUp: Boolean = true,
    ) {
        this.headingDeg = CompassMath.normalizeAngleDeg(headingDeg)
        this.headingAccuracy = headingAccuracy
        this.headingUp = headingUp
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
        hitTargets.clear()
        val w = width.toFloat()
        val h = height.toFloat()
        val cx = w / 2f
        val cy = h / 2f
        val maxR = min(cx, cy) - 18f * density
        if (maxR <= 20f) return

        // RADAR-1: the "Me" cone is always visible. Its width is the compass accuracy:
        // a wide cone means "the heading is uncertain", not a wider field of view.
        val reliablePrimary = pairedPeers.firstOrNull { it.directionReliable && it.bearingDeg != null }
        val gateEval = reliablePrimary?.let {
            compassGate.evaluate(headingDeg, it.bearingDeg ?: headingDeg)
        }
        val halfAngle = CompassAccuracy.coneHalfAngleDeg(headingAccuracy).toFloat()
        // Heading-up: the cone points at the top. North-up: it points at the real heading.
        val coneCenter = if (headingUp) -90f else headingDeg.toFloat() - 90f
        oval.set(cx - maxR, cy - maxR, cx + maxR, cy + maxR)
        canvas.drawArc(
            oval,
            coneCenter - halfAngle,
            halfAngle * 2f,
            true,
            if (gateEval?.inGate == true) coneInGatePaint else conePaint,
        )

        // Rotating compass crosshairs + N/E/S/W labels. North-up mode keeps the card fixed.
        canvas.save()
        if (headingUp) canvas.rotate(-headingDeg.toFloat(), cx, cy)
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

        // 3 concentric band rings (CAL-2): Very close (0.33), Nearby (0.66), Far (1.0)
        val rings = listOf(0.33f to "Very close", 0.66f to "Nearby", 1.0f to "Far")
        for ((frac, tag) in rings) {
            val r = maxR * frac
            canvas.drawCircle(cx, cy, r, ringPaint)
            canvas.drawText(tag, cx, cy - r + 11f * density, ringLabelPaint)
        }

        // Center self dot + a small forward triangle: the cone shows where "in front" is.
        canvas.drawCircle(cx, cy, 6f * density, selfPaint)
        canvas.drawCircle(cx, cy, 6f * density, selfStrokePaint)
        canvas.save()
        if (!headingUp) canvas.rotate(headingDeg.toFloat(), cx, cy)
        selfArrow.reset()
        selfArrow.moveTo(cx, cy - 15f * density)
        selfArrow.lineTo(cx - 5.5f * density, cy - 4f * density)
        selfArrow.lineTo(cx + 5.5f * density, cy - 4f * density)
        selfArrow.close()
        canvas.drawPath(selfArrow, selfPaint)
        canvas.restore()

        val reliablePeers = pairedPeers.filter {
            it.proximity != ProximityBucket.OUT_OF_RANGE && it.directionReliable && it.bearingDeg != null
        }
        // r5 (#4682): translucent uncertainty wedge behind approximate GPS/NET blips.
        for (peer in reliablePeers) {
            if (!peer.approximate) continue
            val halfAngle = (peer.uncertaintyDeg ?: continue).toFloat().coerceIn(2f, 90f)
            val normDist = peer.radarDistanceM?.let { gpsRingFraction(it) }
                ?: RssiBandClassifier.radarRingFraction(peer.proximity, peer.filteredRssiDbm).toFloat()
            val bearing = peer.bearingDeg ?: continue
            val relDeg = RadarHeading.relativeBearingDeg(bearing, headingDeg, headingUp)
            val r = maxR * normDist
            val arcRect = RectF(cx - r, cy - r, cx + r, cy + r)
            canvas.drawArc(arcRect, (relDeg - 90.0).toFloat() - halfAngle, halfAngle * 2f, true, wedgePaint)
        }
        for (peer in reliablePeers) {
            val normDist = peer.radarDistanceM?.let { gpsRingFraction(it) }
                ?: RssiBandClassifier.radarRingFraction(peer.proximity, peer.filteredRssiDbm).toFloat()
            val bearing = peer.bearingDeg ?: continue
            val relDeg = RadarHeading.relativeBearingDeg(bearing, headingDeg, headingUp)
            val rad = Math.toRadians(relDeg - 90.0)
            val px = cx + (maxR * normDist * cos(rad)).toFloat()
            val py = cy + (maxR * normDist * sin(rad)).toFloat()

            blipPaint.color = if (peer.isPaired) violet else orange
            canvas.drawCircle(px, py, 5.5f * density, blipPaint)
            canvas.drawCircle(px, py, 5.5f * density, blipStrokePaint)
            hitTargets.add(HitTarget(peer, px, py))

            val label = (if (peer.approximate) "~ " else "") + "${peer.displayName} \u00B7 ${peer.proximityLabel}"
            drawPeerPill(canvas, px, py, label)
        }

        // RADAR-1b: unknown-direction friends are still visible: a dot + "?" + name on their
        // distance ring, in evenly spread STABLE slots (not a bearing, not derived from user id).
        val unknownPeers = pairedPeers
            .filter { it.proximity != ProximityBucket.OUT_OF_RANGE && !(it.directionReliable && it.bearingDeg != null) }
            .sortedBy { it.displayName.lowercase() }
        val slots = RadarHeading.unknownDirectionSlotAngles(unknownPeers.size)
        for ((index, peer) in unknownPeers.withIndex()) {
            val normDist = peer.radarDistanceM?.let { gpsRingFraction(it) }
                ?: RssiBandClassifier.radarRingFraction(peer.proximity, peer.filteredRssiDbm).toFloat()
            val ringRadius = (maxR * normDist).toFloat()
            canvas.drawCircle(cx, cy, ringRadius, unknownRingPaint)

            // Canvas 0 = right, +90 = down: the slot angle is already the Canvas angle.
            val rad = Math.toRadians(slots[index])
            val px = cx + (ringRadius * cos(rad)).toFloat()
            val py = cy + (ringRadius * sin(rad)).toFloat()

            blipPaint.color = if (peer.isPaired) violet else orange
            canvas.drawCircle(px, py, 6f * density, blipPaint)
            canvas.drawCircle(px, py, 6f * density, blipStrokePaint)
            canvas.drawText("?", px, py + 3.5f * density, blipTextPaint)
            hitTargets.add(HitTarget(peer, px, py))

            drawPeerPill(canvas, px, py, "${peer.displayName} \u00B7 ${peer.proximityLabel} \u00B7 ?")
        }

        if (unknownPeers.isNotEmpty()) {
            // Legend above the outer ring so it never sits on a bottom/left/right dot.
            val label = ReleaseWording.DIRECTION_UNKNOWN
            val y = cy - maxR - 4f * density
            canvas.drawText(label, cx, y, unknownFooterPaint)
        }
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                val hit = findHit(event.x, event.y) ?: return false
                pressedPeerId = hit.userId.toHex()
                return true
            }
            MotionEvent.ACTION_UP -> {
                val hit = findHit(event.x, event.y)
                val pressed = pressedPeerId
                pressedPeerId = null
                if (hit != null && pressed != null && hit.userId.toHex() == pressed) {
                    performClick()
                    onPeerTap?.invoke(hit)
                    return true
                }
                return false
            }
            MotionEvent.ACTION_CANCEL -> {
                pressedPeerId = null
                return true
            }
        }
        return super.onTouchEvent(event)
    }

    override fun performClick(): Boolean {
        super.performClick()
        return true
    }

    private fun findHit(x: Float, y: Float): PeerSnapshot? {
        // RADAR-1b: 24 dp touch target around a dot.
        val maxDist = 24f * density
        val maxSq = maxDist * maxDist
        var best: PeerSnapshot? = null
        var bestSq = maxSq
        for (target in hitTargets) {
            val dx = target.x - x
            val dy = target.y - y
            val sq = dx * dx + dy * dy
            if (sq <= bestSq) {
                bestSq = sq
                best = target.peer
            }
        }
        return best
    }

    private fun drawPeerPill(canvas: Canvas, px: Float, py: Float, label: String) {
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

    /** r5: GPS distance -> radar radius (iOS uses 5 m / 12 m / 25 m for the outer ring). */
    private fun gpsRingFraction(distanceM: Double): Float {
        if (!distanceM.isFinite()) return 0.1f
        return (distanceM / 25.0).coerceIn(0.10, 1.0).toFloat()
    }
}
