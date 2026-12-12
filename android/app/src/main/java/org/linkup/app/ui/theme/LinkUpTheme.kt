package org.linkup.app.ui.theme

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.widget.TextView

/**
 * REDESIGN-1 LinkUp design tokens (dark-only).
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
    val background: Int = 0xFF000000.toInt()              // #000000
    val surface1: Int = 0xFF0C0D0C.toInt()                // #0C0D0C
    val surface2: Int = 0xFF161816.toInt()                // #161816
    val surface3: Int = 0xFF191B19.toInt()                // #191B19

    // --- Glass card: white 5% fill + white 9% border, radius 22dp ---
    val glassFill: Int = 0x0DFFFFFF                       // white @ 5%  (0.05 * 255 = 12.75)
    val glassBorder: Int = 0x17FFFFFF                     // white @ 9%  (0.09 * 255 = 22.95)
    const val CARD_RADIUS_DP: Float = 22f

    // --- Text ---
    val textPrimary: Int = 0xFFFFFFFF.toInt()             // white
    val textSecondary: Int = 0xA8FFFFFF.toInt()           // white @ 66%
    val textTertiary: Int = 0x75FFFFFF                    // white @ 46%

    // --- Accent (neon green), secondary people accent (violet/pink), alert (coral) ---
    val accent: Int = 0xFF00FF00.toInt()                  // #00FF00 primary buttons, radar, highlights
    val accentSoft: Int = 0x2900FF00.toInt()              // #00FF00 @ 16%
    val onAccent: Int = 0xFF000000.toInt()                // black text/icons on ANY solid accent (WCAG AA)
    val violet: Int = 0xFFE24CF8.toInt()                  // #E24CF8 people / messages / QR frame (tokens.md §1b)
    val violetSoft: Int = 0x29E24CF8.toInt()              // #E24CF8 @ 16% (avatars, own bubble, violet chips)
    val violetGlow: Int = 0x12DF0BF6.toInt()              // #DF0BF6 @ 7% (featured-card tint / subtle glow)
    val alert: Int = 0xFFFF6A60.toInt()                   // #FF6A60 errors, announcements, urgent alerts
    val alertSoft: Int = 0x29FF6A60.toInt()               // #FF6A60 @ 16%

    /**
     * REDESIGN-3 (tokens.md rule 2 + §6 Android): one active tab style for every tab — no per-tab
     * colour. The pill is solid green and the icon/label on it is black, so the tab bar reads the
     * same on Radar, Conversations and Stages.
     */
    fun tabAccent(tabIndex: Int): Int = accent

    fun tabPillFill(tabIndex: Int): Int = tabAccent(tabIndex)

    /** Icon/label colour drawn on the active tab pill (black on solid green, WCAG AA). */
    fun tabActiveInk(tabIndex: Int): Int = onAccent

    /** Friend initial-letter avatar circle: violetSoft fill + thin violet@45% ring. */
    fun friendAvatar(context: Context): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(violetSoft)
            setStroke(dp(context, 1f).toInt().coerceAtLeast(1), withAlpha(violet, 0.45f))
        }

    /** Own outgoing chat bubble: VioletSoft fill + subtle violet hairline (pair with white text). */
    fun violetBubble(context: Context, radiusDp: Float = 16f): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(violetSoft)
            cornerRadius = dp(context, radiusDp)
            setStroke(dp(context, 1f).toInt().coerceAtLeast(1), withAlpha(violet, 0.40f))
        }

    /** QR code plate frame: crisp white plate framed by violet border (REDESIGN-2). */
    fun qrFrame(context: Context, radiusDp: Float = 14f): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(Color.WHITE)
            cornerRadius = dp(context, radiusDp)
            setStroke(dp(context, 2.5f).toInt().coerceAtLeast(2), violet)
        }

    /** Featured violet-tinted card (e.g. My LinkUp Code card): violetGlow over surface + violet@35% stroke. */
    fun featuredVioletCard(context: Context, radiusDp: Float = 16f): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(compositeOver(violetGlow, surface2))
            cornerRadius = dp(context, radiusDp)
            setStroke(dp(context, 1f).toInt().coerceAtLeast(1), withAlpha(violet, 0.35f))
        }

    /** Announcements card background with coral accent border (stronger when unread). */
    fun announcementCard(context: Context, hasUnread: Boolean, radiusDp: Float = 14f): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            setColor(surface2)
            cornerRadius = dp(context, radiusDp)
            setStroke(
                dp(context, if (hasUnread) 1.5f else 1f).toInt().coerceAtLeast(1),
                if (hasUnread) alert else withAlpha(alert, 0.35f),
            )
        }

    /** Alpha-composites foreground [fg] over opaque background [bg]. */
    fun compositeOver(fg: Int, bg: Int): Int {
        val a = ((fg ushr 24) and 0xFF) / 255f
        val inv = 1f - a
        val r = (((fg ushr 16) and 0xFF) * a + ((bg ushr 16) and 0xFF) * inv + 0.5f).toInt().coerceIn(0, 255)
        val g = (((fg ushr 8) and 0xFF) * a + ((bg ushr 8) and 0xFF) * inv + 0.5f).toInt().coerceIn(0, 255)
        val b = ((fg and 0xFF) * a + (bg and 0xFF) * inv + 0.5f).toInt().coerceIn(0, 255)
        return (0xFF shl 24) or (r shl 16) or (g shl 8) or b
    }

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

    /** Apply heading style (uppercase, condensed, heavy) to a TextView. */
    fun styleHeading(view: TextView) {
        view.typeface = headingTypeface
        view.isAllCaps = true
        view.letterSpacing = 0.02f
    }
}
