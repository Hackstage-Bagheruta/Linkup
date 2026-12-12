package org.linkup.app.ui.theme

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/**
 * REDESIGN-2 (886fc4d9) token & WCAG contrast verification against docs/design/tokens.md §1b.
 */
class LinkUpThemeTest {

    @Test
    fun tokensMatchDesignSpecSection1b() {
        assertEquals(0xFF00FF00.toInt(), LinkUpTheme.accent)
        assertEquals(0x2900FF00.toInt(), LinkUpTheme.accentSoft)
        assertEquals(0xFF000000.toInt(), LinkUpTheme.onAccent)
        assertEquals(0xFFE24CF8.toInt(), LinkUpTheme.violet)
        assertEquals(0x29E24CF8.toInt(), LinkUpTheme.violetSoft)
        assertEquals(0x12DF0BF6.toInt(), LinkUpTheme.violetGlow)
        assertEquals(0xFFFF6A60.toInt(), LinkUpTheme.alert)
        assertEquals(0x29FF6A60.toInt(), LinkUpTheme.alertSoft)
    }

    @Test
    fun everyTabSharesOneActiveStyle() {
        // REDESIGN-3 (tokens.md rule 2 + §6): no per-tab colour. Same green pill, black icon/label.
        for (tab in 0..2) {
            assertEquals(LinkUpTheme.accent, LinkUpTheme.tabAccent(tab))
            assertEquals(LinkUpTheme.accent, LinkUpTheme.tabPillFill(tab))
            assertEquals(LinkUpTheme.onAccent, LinkUpTheme.tabActiveInk(tab))
        }
    }

    @Test
    fun solidAccentsAndVioletSoftPassWcagAA() {
        // Black text on any solid accent (green, violet, coral) >= 4.5:1
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.accent) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.violet) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.alert) >= 4.5)

        // Violet text on dark surfaces >= 4.5:1
        assertTrue(contrastRatio(LinkUpTheme.violet, LinkUpTheme.background) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.violet, LinkUpTheme.surface2) >= 4.5)

        // White text on own-bubble VioletSoft composited over black canvas >= 4.5:1
        val ownBubbleBg = LinkUpTheme.compositeOver(LinkUpTheme.violetSoft, LinkUpTheme.background)
        assertTrue(contrastRatio(LinkUpTheme.textPrimary, ownBubbleBg) >= 4.5)
    }

    private fun contrastRatio(fg: Int, bg: Int): Double {
        val l1 = relativeLuminance(fg)
        val l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private fun relativeLuminance(argb: Int): Double {
        fun channel(v: Int): Double {
            val s = v / 255.0
            return if (s <= 0.03928) s / 12.92 else ((s + 0.055) / 1.055).pow(2.4)
        }
        val r = channel((argb ushr 16) and 0xFF)
        val g = channel((argb ushr 8) and 0xFF)
        val b = channel(argb and 0xFF)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}
