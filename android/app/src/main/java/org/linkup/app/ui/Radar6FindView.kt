package org.linkup.app.ui

import android.content.Context
import android.graphics.Canvas
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.view.View
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.min

/**
 * RADAR-6 §Find: self-contained Find-mode view (no Activity wiring).
 *
 * Shows one friend as a big arrow (relative bearing, 0 deg = straight ahead), the r6 distance
 * label under it and an age/accuracy line. FIND-WARMTH's level headline lives in the overlay,
 * so the old RSSI "warmer/colder" sentence is gone from the main Find state.
 * The View owns no state beyond what the setters push; the caller decides when to show it.
 */
class Radar6FindView(context: Context) : View(context) {

    private var bearingDeg: Double? = null
    private var distanceM: Double? = null
    private var ageSec: Long? = null
    private var accuracyM: Double? = null
    private var distanceLabel: String? = null
    private var turnBearingDeg: Double? = null
    private var turnSpreadDeg: Double? = null
    private var compassWedgeDeg: Double? = null

    private val density = resources.displayMetrics.density
    private val accent = LinkUpTheme.accent
    private val primaryText = LinkUpTheme.textPrimary
    private val secondary = LinkUpTheme.textSecondary

    private val arrowFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = accent
    }
    private val arrowStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
        color = LinkUpTheme.withAlpha(primaryText, 0.65f)
    }
    private val noDirectionPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
        color = secondary
        pathEffect = DashPathEffect(floatArrayOf(7f * density, 6f * density), 0f)
    }
    private val distancePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = primaryText
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 40f * density
        textAlign = Paint.Align.CENTER
    }
    private val detailPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = secondary
        textSize = 12f * density
        textAlign = Paint.Align.CENTER
    }
    private val coneFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(accent, 0.22f)
    }
    private val wedgeFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(accent, 0.18f)
    }
    private val coneStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * density
        color = LinkUpTheme.withAlpha(accent, 0.85f)
    }
    private val arrowPath = Path()
    private val conePath = Path()
    private val coneBounds = RectF()

    /** Relative bearing in degrees (0 = ahead, +90 = right); null hides the arrow ("no direction"). */
    fun setBearing(relativeDeg: Double?) {
        bearingDeg = relativeDeg?.takeIf { it.isFinite() }
        invalidate()
    }

    /** [label] is the r6 label ("60 m", "~30 m", "close by (~14 m)"); null falls back to [m]. */
    fun setDistance(m: Double?, ageSec: Long?, accuracyM: Double?, label: String? = null) {
        distanceM = m?.takeIf { it.isFinite() && it >= 0.0 }
        this.ageSec = ageSec?.takeIf { it >= 0 }
        this.accuracyM = accuracyM?.takeIf { it.isFinite() && it > 0.0 }
        distanceLabel = label
        invalidate()
    }

    /** #9044: ±sigma wedge behind the compass arrow; null or <= 0 hides it. */
    fun setCompassWedge(halfAngleDeg: Double?) {
        compassWedgeDeg = halfAngleDeg?.takeIf { it.isFinite() && it > 0.0 }
        invalidate()
    }

    /**
     * LOC-RSSI-EST C2: body-turn cone. [relativeBearingDeg] is the cone centre on screen (0 = ahead),
     * [spreadDeg] its half-width; null hides the cone (no estimate).
     */
    fun setTurnCone(relativeBearingDeg: Double?, spreadDeg: Double?) {
        turnBearingDeg = relativeBearingDeg?.takeIf { it.isFinite() }
        turnSpreadDeg = spreadDeg?.takeIf { it.isFinite() && it > 0.0 }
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
        if (w <= 0f || h <= 0f) return
        val cx = w / 2f

        val arrowCy = h * 0.34f
        val arrowSize = min(w, h) * 0.22f

        // LOC-RSSI-EST C2 body-turn cone: a wedge centred on the estimated bearing, never a dot.
        val coneBearing = turnBearingDeg
        val coneSpread = turnSpreadDeg
        if (coneBearing != null && coneSpread != null) {
            val half = coneSpread.coerceIn(5.0, 90.0).toFloat()
            val radius = min(w, h) * 0.34f
            coneBounds.set(cx - radius, arrowCy - radius, cx + radius, arrowCy + radius)
            canvas.save()
            canvas.rotate(coneBearing.toFloat(), cx, arrowCy)
            conePath.reset()
            conePath.moveTo(cx, arrowCy)
            // 0 deg points up: arc starts at -90 deg (12 o'clock) minus the half-width.
            conePath.arcTo(coneBounds, -90f - half, 2f * half, true)
            conePath.close()
            canvas.drawPath(conePath, coneFill)
            canvas.drawPath(conePath, coneStroke)
            canvas.restore()
        }

        val bearing = bearingDeg
        if (bearing != null) {
            val wedge = compassWedgeDeg
            if (wedge != null) {
                val half = wedge.coerceIn(1.0, 90.0).toFloat()
                val radius = min(w, h) * 0.32f
                coneBounds.set(cx - radius, arrowCy - radius, cx + radius, arrowCy + radius)
                canvas.save()
                canvas.rotate(bearing.toFloat(), cx, arrowCy)
                conePath.reset()
                conePath.moveTo(cx, arrowCy)
                conePath.arcTo(coneBounds, -90f - half, 2f * half, true)
                conePath.close()
                canvas.drawPath(conePath, wedgeFill)
                canvas.restore()
            }
            // Rotate only the arrow: 0 deg points up, +90 deg points right (canvas +90 = down).
            canvas.save()
            canvas.rotate(bearing.toFloat(), cx, arrowCy)
            arrowPath.reset()
            arrowPath.moveTo(cx, arrowCy - arrowSize)
            arrowPath.lineTo(cx - arrowSize * 0.62f, arrowCy + arrowSize * 0.42f)
            arrowPath.lineTo(cx, arrowCy + arrowSize * 0.12f)
            arrowPath.lineTo(cx + arrowSize * 0.62f, arrowCy + arrowSize * 0.42f)
            arrowPath.close()
            canvas.drawPath(arrowPath, arrowFill)
            canvas.drawPath(arrowPath, arrowStroke)
            canvas.restore()
        } else {
            canvas.drawCircle(cx, arrowCy, arrowSize * 0.72f, noDirectionPaint)
            canvas.drawText("?", cx, arrowCy + 10f * density, distancePaint)
        }

        // Distance: the r6 label when the caller has one, else the raw metres.
        val distanceText = distanceLabel?.takeIf { it.isNotBlank() }
            ?: distanceM?.let { "${Math.round(it)} m" }
            ?: "\u2014"
        val distanceCy = h * 0.68f
        canvas.drawText(distanceText, cx, distanceCy, distancePaint)

        val detail = detailLine()
        if (detail.isNotEmpty()) {
            canvas.drawText(detail, cx, distanceCy + 22f * density, detailPaint)
        }
    }

    /** "updated 2 s ago · ±5 m accuracy", with the available parts only. */
    private fun detailLine(): String {
        val parts = ArrayList<String>(2)
        ageSec?.let { age ->
            parts.add(if (age == 0L) "updated just now" else "updated $age s ago")
        }
        accuracyM?.let { acc -> parts.add("\u00B1${Math.round(acc)} m accuracy") }
        return parts.joinToString(" \u00B7 ")
    }
}
