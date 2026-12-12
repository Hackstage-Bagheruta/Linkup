package org.linkup.app.ui.theme

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.widget.TextView

/**
 * REDESIGN-2 LinkUp design tokens (dark-only, green / violet / coral).
 *
 * Source of truth: docs/design/tokens.md — keep every value below in sync with that file.
 *
 * The Android app is built with plain android.view Views (no Jetpack Compose / Material3
 * dependency), so tokens are exposed as ARGB ints, dp values, a Typeface and
 * GradientDrawable factories rather than a Compose ColorScheme.
 */
object LinkUpTheme {
    /** The redesign ships a single dark scheme. */
    const val IS_DARK: Boolean = true

    // --- Backgrounds & surfaces ---
    val background: Int = 0xFF000000.toInt()               // #000000
    val surface1: Int = 0xFF0C0D0C.toInt()                // #0C0D0C
    val surface2: Int = 0xFF161816.toInt()                // #161816
    val surface3: Int = 0xFF191B19.toInt()                // #191B19

    // --- Glass card: white 5% fill + white 9% border, radius 22dp ---
    val glassFill: Int = 0x0DFFFFFF.toInt()               // white @ 5%
    val glassBorder: Int = 0x17FFFFFF.toInt()             // white @ 9%
    const val CARD_RADIUS_DP: Float = 22f

    // --- Text ---
    val textPrimary: Int = 0xFFFFFFFF.toInt()             // white
    val textSecondary: Int = 0xA8FFFFFF.toInt()           // white @ 66%
    val textTertiary: Int = 0x75FFFFFF.toInt()            // white @ 46%

    // --- Accent (green: live/radar/BLE), Violet (people/chat/QR), Alert (coral: announcements/urgent/errors) ---
    val accent: Int = 0xFF00FF00.toInt()                  // #00FF00 primary buttons, Radar/Stages selected nav, highlights
    val accentSoft: Int = 0x2900FF00.toInt()              // #00FF00 @ 16% chip background
    val onAccent: Int = 0xFF000000.toInt()                // text/icons on solid accent, violet, or alert fills
    val violet: Int = 0xFFE24CF8.toInt()                  // #E24CF8 people: Conversations tab, friends, QR, unread badges
    val violetSoft: Int = 0x29E24CF8.toInt()              // #E24CF8 @ 16% own chat bubble fill (white text), violet chips
    val violetGlow: Int = 0x1FDF0BF6.toInt()              // #DF0BF6 @ 12% decorative glow behind people/QR surfaces
    val alert: Int = 0xFFFF6A60.toInt()                   // #FF6A60 announcements, urgent queue/crowd, errors
    val alertSoft: Int = 0x29FF6A60.toInt()               // #FF6A60 @ 16% chip background behind coral text

    // --- Typography (sp) ---
    /** Headings: uppercase, condensed, heavy. Built-in system family only — no bundled fonts. */
    val headingTypeface: Typeface by lazy { Typeface.create("sans-serif-condensed", Typeface.BOLD) }
    const val TITLE_SP: Float = 32f
    const val SECTION_SP: Float = 14f

    fun dp(context: Context, value: Float): Float = value * context.resources.displayMetrics.density

    fun withAlpha(color: Int, alphaFraction: Float): Int {
        val a = (alphaFraction.coerceIn(0f, 1f) * 255f + 0.5f).toInt()
        return (color and 0x00FFFFFF) or (a shl 24)
    }

    /** Glass card background (white 5% fill, white 9% 1dp border, 22dp radius). */
    fun glassCard(context: Context, radiusDp: Float = CARD_RADIUS_DP): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(glassFill)
            cornerRadius = dp(context, radiusDp)
            setStroke(dp(context, 1f).toInt().coerceAtLeast(1), glassBorder)
        }

    /**
     * Fully rounded pill (RoundedCornerShape(50%) equivalent). GradientDrawable has no
     * percentage radius, so an oversized radius is used; Skia clamps it to half the height.
     */
    fun pill(context: Context, fillColor: Int, strokeColor: Int? = null): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(fillColor)
            cornerRadius = dp(context, 999f)
            if (strokeColor != null) setStroke(dp(context, 1f).toInt().coerceAtLeast(1), strokeColor)
        }

    /** Glass pill: glass fill + glass border, fully rounded. */
    fun glassPill(context: Context): GradientDrawable = pill(context, glassFill, glassBorder)

    /** Primary pill button background: neon green fill (pair with [onAccent] text). */
    fun accentPill(context: Context): GradientDrawable = pill(context, accent)

    /** People/chat/QR pill button background: neon violet fill (pair with [onAccent] text). */
    fun violetPill(context: Context): GradientDrawable = pill(context, violet)

    /** Apply heading style (uppercase, condensed, heavy) to a TextView. */
    fun styleHeading(view: TextView) {
        view.typeface = headingTypeface
        view.isAllCaps = true
        view.letterSpacing = 0.02f
    }
}
