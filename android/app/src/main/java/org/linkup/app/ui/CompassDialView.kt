package org.linkup.app.ui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.text.TextPaint
import android.text.TextUtils
import android.view.View
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.cos
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * COMPASS tab (alex 2026-12-13, parity with iOS `CompassDialView`): the round dial in the main slot.
 *
 * - N/E/S/W and the ticks rotate with the phone's true heading; the lubber mark is the top of the phone.
 * - Idle: no friend arrow, the caption says "Tap Find on a friend".
 * - Find active: a friend arrow ONLY when the Find screen itself shows one (the caller passes
 *   `arrowDeg == null` for look_around/no_data), otherwise the caption carries the Find text.
 * - Tapping the dial reopens the Find overlay when a Find is running; the caller decides.
 *
 * The View owns no protocol state: MainActivity pushes heading/arrow/name/caption every render tick.
 */
class CompassDialView(context: Context) : View(context) {

    private var headingDeg: Double = 0.0
    private var arrowDeg: Double? = null
    private var friendName: String? = null
    private var caption: String = DEFAULT_CAPTION

    /** Called on a tap; MainActivity reopens Find only when a session is active. */
    var onTap: (() -> Unit)? = null

    private val density = resources.displayMetrics.density
    private val textPrimary = LinkUpTheme.textPrimary
    private val textSecondary = LinkUpTheme.textSecondary
    private val textTertiary = LinkUpTheme.textTertiary
    private val accent = LinkUpTheme.accent
    private val violet = LinkUpTheme.violet
    private val red = LinkUpTheme.alert

    private val dialFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = LinkUpTheme.withAlpha(LinkUpTheme.surface1, 0.85f)
    }
    private val dialStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = LinkUpTheme.withAlpha(textSecondary, 0.55f)
    }
    private val tickPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        strokeWidth = 2f * density
        strokeCap = Paint.Cap.ROUND
    }
    private val cardinalPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 16f * density
    }
    private val namePaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        textSize = 15f * density
        color = textPrimary
    }
    private val captionPaint = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        textSize = 12f * density
        color = textSecondary
    }
    private val arrowFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = violet
    }
    private val arrowStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
        color = LinkUpTheme.withAlpha(textPrimary, 0.65f)
    }
    private val lubberPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = accent
    }
    private val arrowPath = Path()

    init {
        isClickable = true
        isFocusable = true
        contentDescription = accessibilityText()
    }

    fun setState(headingDeg: Double, arrowDeg: Double?, friendName: String?, caption: String) {
        this.headingDeg = if (headingDeg.isFinite()) headingDeg else 0.0
        this.arrowDeg = arrowDeg?.takeIf { it.isFinite() }
        this.friendName = friendName?.takeIf { it.isNotBlank() }
        this.caption = caption.ifBlank { DEFAULT_CAPTION }
        contentDescription = accessibilityText()
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val desiredHeight = (300 * density).roundToInt()
        val resolvedWidth = if (width > 0) width else (240 * density).roundToInt()
        setMeasuredDimension(resolvedWidth, resolveSize(desiredHeight, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w <= 0f || h <= 0f) return
        val cx = w / 2f
        val radius = min(w * 0.36f, h * 0.36f)
        val cy = radius + 14f * density

        canvas.drawCircle(cx, cy, radius, dialFill)
        canvas.drawCircle(cx, cy, radius, dialStroke)

        // Ticks every 30 degrees, rotating with the heading.
        for (i in 0 until 12) {
            val angle = Math.toRadians(i * 30.0 - headingDeg)
            val inner = radius - (if (i % 3 == 0) 14f else 8f) * density
            val outer = radius - 3f * density
            tickPaint.color = if (i % 3 == 0) textSecondary else textTertiary
            canvas.drawLine(
                cx + (inner * sin(angle)).toFloat(),
                cy - (inner * cos(angle)).toFloat(),
                cx + (outer * sin(angle)).toFloat(),
                cy - (outer * cos(angle)).toFloat(),
                tickPaint,
            )
        }

        // Cardinals stay upright; only their position turns with the heading.
        val cardinals = listOf("N" to 0.0, "E" to 90.0, "S" to 180.0, "W" to 270.0)
        val cardinalRadius = radius - 32f * density
        for ((label, bearing) in cardinals) {
            val angle = Math.toRadians(bearing - headingDeg)
            cardinalPaint.color = if (label == "N") red else textSecondary
            cardinalPaint.textSize = (if (label == "N") 19f else 15f) * density
            val x = cx + (cardinalRadius * sin(angle)).toFloat()
            val y = cy - (cardinalRadius * cos(angle)).toFloat() + 6f * density
            canvas.drawText(label, x, y, cardinalPaint)
        }

        // Lubber mark: the top of the phone.
        val lubber = Path().apply {
            moveTo(cx, cy - radius - 2f * density)
            lineTo(cx - 7f * density, cy - radius - 14f * density)
            lineTo(cx + 7f * density, cy - radius - 14f * density)
            close()
        }
        canvas.drawPath(lubber, lubberPaint)

        // Friend arrow only when the caller (FindCompass/pinGuidance) says it is known.
        val deg = arrowDeg
        if (deg != null) {
            canvas.save()
            canvas.rotate(deg.toFloat(), cx, cy)
            arrowPath.reset()
            val size = radius * 0.42f
            arrowPath.moveTo(cx, cy - size)
            arrowPath.lineTo(cx - size * 0.62f, cy + size * 0.42f)
            arrowPath.lineTo(cx, cy + size * 0.12f)
            arrowPath.lineTo(cx + size * 0.62f, cy + size * 0.42f)
            arrowPath.close()
            canvas.drawPath(arrowPath, arrowFill)
            canvas.drawPath(arrowPath, arrowStroke)
            canvas.restore()
        } else {
            val dot = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.FILL
                color = textTertiary
            }
            canvas.drawCircle(cx, cy, 4f * density, dot)
        }

        var textY = cy + radius + 24f * density
        friendName?.let { name ->
            canvas.drawText(ellipsize(name, namePaint, w - 32f * density), cx, textY, namePaint)
            textY += 18f * density
        }
        val captionText = ellipsize(caption, captionPaint, w - 32f * density)
        canvas.drawText(captionText, cx, textY, captionPaint)
    }

    override fun performClick(): Boolean {
        super.performClick()
        onTap?.invoke()
        return true
    }

    private fun ellipsize(text: String, paint: TextPaint, width: Float): String {
        if (width <= 0f) return text
        return TextUtils.ellipsize(text, paint, width, TextUtils.TruncateAt.END).toString()
    }

    private fun accessibilityText(): String {
        val heading = ((headingDeg % 360) + 360) % 360
        val parts = ArrayList<String>(3)
        parts.add("Compass, heading ${heading.roundToInt()} degrees")
        friendName?.let { parts.add("Finding $it") }
        arrowDeg?.let { parts.add("friend arrow shown") }
        parts.add(caption)
        return parts.joinToString(". ")
    }

    private companion object {
        const val DEFAULT_CAPTION = "Tap Find on a friend"
    }
}
