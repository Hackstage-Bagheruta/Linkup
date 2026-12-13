package org.linkup.app.map

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import org.linkup.app.ui.theme.LinkUpTheme
import kotlin.math.ceil
import kotlin.math.max

/**
 * Generates crisp offline Bitmaps for POI badges and UTF-8 feature name pills.
 * Eliminates any dependency on remote MapLibre glyph/sprite servers (100% Airplane-Mode safe).
 */
object MapIconFactory {

    fun createPoiBadgeBitmap(kind: String, density: Float): Bitmap {
        val sizePx = max(28, (30f * density).toInt())
        val bmp = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val cx = sizePx / 2f
        val cy = sizePx / 2f
        val radius = (sizePx / 2f) - (2f * density)

        // Subtle drop halo
        val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = MapPalette.scrimOver(MapPalette.SHADOW_HEX, 0.353f)
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy + density, radius, shadowPaint)

        // Colored badge fill
        val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = MapPalette.colorOf(MapPalette.hexForKind(kind))
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy, radius, fillPaint)

        // Crisp white ring
        val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = LinkUpTheme.textPrimary
            style = Paint.Style.STROKE
            strokeWidth = 2f * density
        }
        canvas.drawCircle(cx, cy, radius, strokePaint)

        // Short center glyph (WC, +, i, IN, etc.)
        val glyph = MapPalette.shortGlyphForKind(kind)
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (kind == "charging" || kind == "info") {
                MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX)
            } else {
                LinkUpTheme.textPrimary
            }
            textAlign = Paint.Align.CENTER
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            textSize = (if (glyph.length >= 2) 10.5f else 14f) * density
        }
        val fm = textPaint.fontMetrics
        val baseline = cy - (fm.ascent + fm.descent) / 2f
        canvas.drawText(glyph, cx, baseline, textPaint)
        return bmp
    }

    fun createLabelPillBitmap(
        text: String,
        kind: String,
        darkMode: Boolean,
        density: Float,
    ): Bitmap {
        val isStage = kind == "stage"
        val display = if (text.length > 26) text.take(25) + "\u2026" else text
        val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = if (isStage) {
                LinkUpTheme.textPrimary
            } else if (darkMode) {
                MapPalette.colorOf(MapPalette.LABEL_INK_DARK_HEX)
            } else {
                MapPalette.colorOf(MapPalette.INK_ON_LIGHT_HEX)
            }
            typeface = Typeface.create(Typeface.DEFAULT, if (isStage) Typeface.BOLD else Typeface.NORMAL)
            textSize = (if (isStage) 12.5f else 11f) * density
        }
        val padH = (if (isStage) 10f else 8f) * density
        val padV = (if (isStage) 5f else 4f) * density
        val dotSpace = if (isStage) 0f else 10f * density
        val textW = textPaint.measureText(display)
        val fm = textPaint.fontMetrics
        val textH = fm.descent - fm.ascent

        val widthPx = max(24, ceil(textW + padH * 2f + dotSpace + 2f * density).toInt())
        val heightPx = max(20, ceil(textH + padV * 2f + 2f * density).toInt())

        val bmp = Bitmap.createBitmap(widthPx, heightPx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val rect = RectF(density, density, widthPx - density, heightPx - density)
        val corner = heightPx / 2f

        val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = when {
                isStage -> MapPalette.colorOf(MapPalette.STAGE_HEX)
                darkMode -> MapPalette.scrimOver(MapPalette.GLYPH_PLATE_DARK_HEX, 0.863f)
                else -> MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.922f)
            }
        }
        canvas.drawRoundRect(rect, corner, corner, bgPaint)

        val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = density
            color = when {
                isStage -> MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.706f)
                darkMode -> MapPalette.scrimOver(MapPalette.INK_ON_DARK_HEX, 0.314f)
                else -> MapPalette.scrimOver(MapPalette.SHADOW_HEX, 0.216f)
            }
        }
        canvas.drawRoundRect(rect, corner, corner, borderPaint)

        if (!isStage) {
            val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                style = Paint.Style.FILL
                color = MapPalette.colorOf(MapPalette.hexForKind(kind, darkMode))
            }
            val dotRadius = 3.5f * density
            canvas.drawCircle(rect.left + padH + dotRadius, rect.centerY(), dotRadius, dotPaint)
        }

        val textX = rect.left + padH + dotSpace
        val baseline = rect.centerY() - (fm.ascent + fm.descent) / 2f
        canvas.drawText(display, textX, baseline, textPaint)
        return bmp
    }
}
