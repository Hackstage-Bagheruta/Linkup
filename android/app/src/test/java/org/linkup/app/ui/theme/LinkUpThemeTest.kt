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
            assertEquals(LinkUpTheme.accent, LinkUpTheme.tabActive)
            assertEquals(LinkUpTheme.onAccent, LinkUpTheme.onTabActive)
        }
    }

    @Test
    fun surfacesAndTextMatchDesignSpecSection1() {
        // Names follow tokens.md §1, so the Android side and the token file cannot drift apart again.
        assertEquals(0xFF000000.toInt(), LinkUpTheme.background)
        assertEquals(0xFF0C0D0C.toInt(), LinkUpTheme.surface0)
        assertEquals(0xFF161816.toInt(), LinkUpTheme.surface1)
        assertEquals(0xFF191B19.toInt(), LinkUpTheme.surface2)
        assertEquals(0xFFFFFFFF.toInt(), LinkUpTheme.textPrimary)
        assertEquals(0xA8FFFFFF.toInt(), LinkUpTheme.textSecondary)
        assertEquals(0x75FFFFFF.toInt(), LinkUpTheme.textTertiary)
        assertEquals(0x0DFFFFFF, LinkUpTheme.glassFill)
        assertEquals(0x17FFFFFF, LinkUpTheme.glassBorder)
    }

    @Test
    fun crowdAliasesMatchIosAndTheCrowdScaleOwner() {
        // tokens.md §1c: iOS exposes `LUColor.crowd0..4`; Android exposes the same names.
        assertEquals(0xFF00FF00.toInt(), LinkUpTheme.crowd0)
        assertEquals(0xFF00FF00.toInt(), LinkUpTheme.crowd1)
        assertEquals(0xFFFFE14D.toInt(), LinkUpTheme.crowd2)
        assertEquals(0xFFFF9F1C.toInt(), LinkUpTheme.crowd3)
        assertEquals(0xFFFF3B30.toInt(), LinkUpTheme.crowd4)
        assertEquals(CrowdScale.colorForLevel(0), LinkUpTheme.crowd0)
        assertEquals(CrowdScale.colorForLevel(2), LinkUpTheme.crowd2)
        assertEquals(CrowdScale.colorForLevel(4), LinkUpTheme.crowd4)
    }

    @Test
    fun warmthScaleMatchesIosSystemColours() {
        // tokens.md §1d: iOS `FindFriendView.levelColor` returns the semantic system colours
        // .red .orange .yellow .teal .blue; these are the ARGB values it paints on the dark scheme.
        // Pinned here so the scale cannot drift while WarmthUi just maps level -> token.
        assertEquals(0xFFFF453A.toInt(), LinkUpTheme.warmthVeryHot)
        assertEquals(0xFFFF9F0A.toInt(), LinkUpTheme.warmthHot)
        assertEquals(0xFFFFD60A.toInt(), LinkUpTheme.warmthWarm)
        assertEquals(0xFF30B0C7.toInt(), LinkUpTheme.warmthCool)
        assertEquals(0xFF0A84FF.toInt(), LinkUpTheme.warmthCold)
    }

    @Test
    fun scrimsStayTranslucentAndQrInkStaysMachineReadable() {
        // Scrims are overlays over map/radar/camera imagery: translucent, never opaque.
        assertTrue((LinkUpTheme.scrim ushr 24) in 1..254)
        assertTrue((LinkUpTheme.scrimLight ushr 24) in 1..254)
        assertTrue((LinkUpTheme.previewScrim ushr 24) in 1..254)
        // A QR code is only scannable with pure black modules on a pure white plate.
        assertEquals(0xFF000000.toInt(), LinkUpTheme.qrInk)
        assertEquals(0xFFFFFFFF.toInt(), LinkUpTheme.qrPlate)
    }

    @Test
    fun solidAccentsAndVioletSoftPassWcagAA() {
        // Black text on any solid accent (green, violet, coral) >= 4.5:1
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.accent) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.violet) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.onAccent, LinkUpTheme.alert) >= 4.5)

        // Violet text on dark surfaces >= 4.5:1
        assertTrue(contrastRatio(LinkUpTheme.violet, LinkUpTheme.background) >= 4.5)
        assertTrue(contrastRatio(LinkUpTheme.violet, LinkUpTheme.surface1) >= 4.5)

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
