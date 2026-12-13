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
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeProvider
import org.linkup.app.ble.PeerSnapshot
import org.linkup.app.protocol.Radar6Plot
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

    /**
     * PARITY `d3f30d7b`: TalkBack support for a self-drawn surface.
     *
     * iOS exposes every friend dot as a real button (`RadarView.swift:251-252`). Here everything is painted in
     * [onDraw], so the dots only exist as hit-test targets. [a11yNodes] is filled at the end of each draw with
     * the same positions the pills use, and [VirtualNodeAccessibilityProvider] publishes them as a virtual tree
     * (framework `AccessibilityNodeProvider`; this app has no AndroidX to use `ExploreByTouchHelper`).
     * Visual output is unchanged: nodes carry bounds, they draw nothing.
     */
    private var a11yNodes: List<AccessibilityLabels.A11yNode> = emptyList()
    private var lastA11yKeys: List<String> = emptyList()
    private val a11yProvider by lazy {
        VirtualNodeAccessibilityProvider(
            host = this,
            nodes = { a11yNodes },
            onNodeClick = { key -> activateA11yNode(key) },
        )
    }
    private var headingDeg: Double = 0.0
    private var headingAccuracy: Int = CompassAccuracy.MEDIUM
    private var headingUp: Boolean = true
    private var pairedPeers: List<PeerSnapshot> = emptyList()
    private var selectedPeerIdx: Int = 0

    /** RADAR-6 r6: when true the canvas draws GPS points + halos instead of r5 RSSI blips. */
    private var r6Active: Boolean = false
    private var r6Points: Map<String, Radar6Plot.Point> = emptyMap()
    private var r6Names: Map<String, String> = emptyMap()
    private var r6ListCount: Int = 0
    private var r6RangeM: Int = 25

    init {
        // The canvas is one focusable node with virtual children; the summary text lives on the container.
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
        isFocusable = true
        contentDescription = ReleaseWording.a11yRadarSummary(0)
    }

    /** RADAR-1b: tapping a dot opens the same friend screen as the list row. */
    var onPeerTap: ((PeerSnapshot) -> Unit)? = null

    /** RADAR-6 Phase 2: tapping an r6 point opens its friend card / Find screen. Key = userId hex. */
    var onR6PointTap: ((String) -> Unit)? = null

    private data class HitTarget(val peer: PeerSnapshot, val x: Float, val y: Float)

    private data class R6HitTarget(val userIdHex: String, val x: Float, val y: Float)

    private val hitTargets = mutableListOf<HitTarget>()
    private val r6HitTargets = mutableListOf<R6HitTarget>()
    private var pressedPeerId: String? = null
    private var pressedR6Id: String? = null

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

    // RADAR-6 r6: translucent uncertainty halo around the point. Alpha grows as the fix gets
    // less informative: exact 0.10, approximate 0.18, close by 0.24 (r6 §2).
    private val r6HaloExactPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(violet, 0.10f)
    }
    private val r6HaloApproxPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(violet, 0.18f)
    }
    private val r6HaloClosePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(violet, 0.24f)
    }
    /** r6 §5: a clamped friend sits on the rim; a tiny arrow says "further this way". */
    private val r6RimArrowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = violet
    }
    private val r6FooterPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = secondary
        textSize = 10f * density
        textAlign = Paint.Align.CENTER
    }
    private val r6RimArrow = Path()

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
        // r6 owns the canvas only when its caller (MainActivity, Phase 2) asks for it.
        this.r6Active = false
        invalidate()
    }

    /**
     * RADAR-6 r6: draw GPS friends as points with an uncertainty halo, at the current range.
     * [points] is keyed by userId hex; [names] is optional (falls back to the last [updateRadar]
     * list so the pill can show "Name · 60 m"). Friends without GPS are NOT drawn here: the
     * view exposes [listCount] for the "N nearby, no direction" footer and the Activity's list.
     */
    fun updateRadar6(
        headingDeg: Double,
        points: Map<String, Radar6Plot.Point>,
        listCount: Int,
        rangeM: Int,
        headingUp: Boolean = true,
        names: Map<String, String> = emptyMap(),
    ) {
        this.headingDeg = CompassMath.normalizeAngleDeg(headingDeg)
        this.headingUp = headingUp
        this.r6Points = points
        this.r6Names = names
        this.r6ListCount = listCount.coerceAtLeast(0)
        this.r6RangeM = if (rangeM > 0) rangeM else 25
        this.r6Active = true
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
        r6HitTargets.clear()
        val w = width.toFloat()
        val h = height.toFloat()
        val cx = w / 2f
        val cy = h / 2f
        val maxR = min(cx, cy) - 18f * density
        if (maxR <= 20f) {
            // Nothing is drawn, so nothing is there for TalkBack either (no stale nodes from the last pass).
            a11yNodes = emptyList()
            contentDescription = ReleaseWording.a11yRadarSummary(0)
            return
        }

        if (r6Active) {
            drawR6(canvas, cx, cy, maxR, h)
            publishA11yNodes()
            return
        }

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

        drawCompassRose(canvas, cx, cy, maxR)

        // 3 concentric band rings (CAL-2): Very close (0.33), Nearby (0.66), Far (1.0)
        val rings = listOf(0.33f to "Very close", 0.66f to "Nearby", 1.0f to "Far")
        for ((frac, tag) in rings) {
            val r = maxR * frac
            canvas.drawCircle(cx, cy, r, ringPaint)
            canvas.drawText(tag, cx, cy - r + 11f * density, ringLabelPaint)
        }

        drawSelfDot(canvas, cx, cy)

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
        publishA11yNodes()
    }

    /**
     * PARITY `d3f30d7b`: turn the just-drawn hit targets into the virtual accessibility tree.
     *
     * Runs at the end of [onDraw] because that is where the real positions exist; the node **set** is published
     * only when its keys change, so a friend drifting across the canvas does not spam `TYPE_WINDOW_CONTENT_CHANGED`.
     */
    private fun publishA11yNodes() {
        val entries = hitTargets.map { target ->
            val directionKnown = target.peer.directionReliable && target.peer.bearingDeg != null
            Triple(target.peer, directionKnown, target.x to target.y)
        }
        val friendNodes = AccessibilityLabels.friendNodes(entries)
        // r6 (GPS points): same node contract, distance label comes from the plotted point.
        val r6Nodes = r6HitTargets.map { target ->
            val point = r6Points[target.userIdHex]
            val name = r6Names[target.userIdHex]
                ?: pairedPeers.firstOrNull { it.userId.toHex() == target.userIdHex }?.displayName
                ?: "Friend"
            AccessibilityLabels.A11yNode(
                key = target.userIdHex,
                text = AccessibilityLabels.friendDotText(name, point?.label),
                hint = ReleaseWording.A11Y_FRIEND_HINT,
                left = target.x - AccessibilityLabels.touchRadiusPx(density),
                top = target.y - AccessibilityLabels.touchRadiusPx(density),
                right = target.x + AccessibilityLabels.touchRadiusPx(density),
                bottom = target.y + AccessibilityLabels.touchRadiusPx(density),
            )
        }
        a11yNodes = (friendNodes + r6Nodes).sortedWith(compareBy({ it.text.lowercase() }, { it.key }))
        contentDescription = AccessibilityLabels.radarSummary(a11yNodes.size)
        val keys = a11yNodes.map { it.key }
        if (keys != lastA11yKeys) {
            lastA11yKeys = keys
            // Posted so no accessibility event is sent from inside a draw pass.
            post { sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED) }
        }
    }

    /** TalkBack "double-tap to activate" on a friend node does what a finger tap on the dot does. */
    private fun activateA11yNode(key: String): Boolean {
        val peer = hitTargets.firstOrNull { it.peer.userId.toHex() == key }?.peer
        if (peer != null) {
            performClick()
            onPeerTap?.invoke(peer)
            return true
        }
        if (r6HitTargets.any { it.userIdHex == key }) {
            performClick()
            onR6PointTap?.invoke(key)
            return true
        }
        return false
    }

    override fun getAccessibilityNodeProvider(): AccessibilityNodeProvider = a11yProvider

    /**
     * RADAR-6 r6: GPS friend = point + halo (r6 §1/§2). Radius = distanceM / rangeM x maxR,
     * clamped points sit on the rim with a small outward arrow; the halo radius is
     * haloM / rangeM x maxR. Compass rose, range rings and the self dot are unchanged; there is
     * no GPS ring/wedge.
     */
    private fun drawR6(canvas: Canvas, cx: Float, cy: Float, maxR: Float, h: Float) {
        drawCompassRose(canvas, cx, cy, maxR)

        // Metre rings: thirds of the current auto-zoom range (25/50/100/250 m).
        val fractions = floatArrayOf(1f / 3f, 2f / 3f, 1f)
        for (frac in fractions) {
            val r = maxR * frac
            canvas.drawCircle(cx, cy, r, ringPaint)
            val metres = Math.round(r6RangeM * frac)
            canvas.drawText("$metres m", cx, cy - r + 11f * density, ringLabelPaint)
        }

        drawSelfDot(canvas, cx, cy)

        val rangeM = r6RangeM.coerceAtLeast(1)
        for ((userIdHex, point) in r6Points) {
            val relDeg = RadarHeading.relativeBearingDeg(point.bearingDeg, headingDeg, headingUp)
            val rad = Math.toRadians(relDeg - 90.0)
            val normDist = (point.distanceM / rangeM).coerceIn(0.0, 1.0).toFloat()
            val r = maxR * normDist
            val px = cx + (r * cos(rad)).toFloat()
            val py = cy + (r * sin(rad)).toFloat()

            // Halo first, so the dot and the label stay crisp on top of it.
            val haloR = (point.haloM / rangeM * maxR).toFloat()
            val haloPaint = when (point.labelKind) {
                "exact" -> r6HaloExactPaint
                "approx" -> r6HaloApproxPaint
                else -> r6HaloClosePaint
            }
            canvas.drawCircle(px, py, haloR.coerceAtLeast(2f * density), haloPaint)

            blipPaint.color = violet
            canvas.drawCircle(px, py, 5.5f * density, blipPaint)
            canvas.drawCircle(px, py, 5.5f * density, blipStrokePaint)
            r6HitTargets.add(R6HitTarget(userIdHex, px, py))

            if (point.clamped) drawRimArrow(canvas, px, py, rad)

            val name = r6Names[userIdHex]
                ?: pairedPeers.firstOrNull { it.userId.toHex() == userIdHex }?.displayName
            val label = if (name.isNullOrBlank()) point.label else "$name \u00B7 ${point.label}"
            drawPeerPill(canvas, px, py, label)
        }

        if (r6ListCount > 0) {
            // The no-GPS list itself is rendered by the Activity (Phase 2); this is only the hint.
            val text = "$r6ListCount nearby, no direction"
            canvas.drawText(text, cx, h - 8f * density, r6FooterPaint)
        }
    }

    /** Small outward triangle: "this friend is beyond the current range". */
    private fun drawRimArrow(canvas: Canvas, px: Float, py: Float, rad: Double) {
        val ux = cos(rad).toFloat()
        val uy = sin(rad).toFloat()
        val tip = 12f * density
        val base = 4f * density
        val half = 4f * density
        r6RimArrow.reset()
        r6RimArrow.moveTo(px + ux * tip, py + uy * tip)
        r6RimArrow.lineTo(px + ux * base - uy * half, py + uy * base + ux * half)
        r6RimArrow.lineTo(px + ux * base + uy * half, py + uy * base - ux * half)
        r6RimArrow.close()
        canvas.drawPath(r6RimArrow, r6RimArrowPaint)
    }

    private fun drawCompassRose(canvas: Canvas, cx: Float, cy: Float, maxR: Float) {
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
    }

    private fun drawSelfDot(canvas: Canvas, cx: Float, cy: Float) {
        // Center self dot + a small forward triangle: the active mode shows where "in front" is.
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
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (r6Active) return handleR6Touch(event)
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

    /** r6 tap: report the userId hex so the Activity can open the friend card / Find (Phase 2). */
    private fun handleR6Touch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                val hit = findR6Hit(event.x, event.y) ?: return false
                pressedR6Id = hit
                return true
            }
            MotionEvent.ACTION_UP -> {
                val hit = findR6Hit(event.x, event.y)
                val pressed = pressedR6Id
                pressedR6Id = null
                if (hit != null && pressed != null && hit == pressed) {
                    performClick()
                    onR6PointTap?.invoke(hit)
                    return true
                }
                return false
            }
            MotionEvent.ACTION_CANCEL -> {
                pressedR6Id = null
                return true
            }
        }
        return super.onTouchEvent(event)
    }

    private fun findR6Hit(x: Float, y: Float): String? {
        val maxDist = 24f * density
        val maxSq = maxDist * maxDist
        var best: String? = null
        var bestSq = maxSq
        for (target in r6HitTargets) {
            val dx = target.x - x
            val dy = target.y - y
            val sq = dx * dx + dy * dy
            if (sq <= bestSq) {
                bestSq = sq
                best = target.userIdHex
            }
        }
        return best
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
