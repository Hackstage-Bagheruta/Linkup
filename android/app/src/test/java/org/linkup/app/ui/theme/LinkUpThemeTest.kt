package org.linkup.app.ui.theme

import android.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class LinkUpThemeTest {

    @Test
    fun redesign2TokensMatchDocsDesignTokens() {
        assertTrue(LinkUpTheme.IS_DARK)
        assertEquals(0xFF00FF00.toInt(), LinkUpTheme.accent)
        assertEquals(0x2900FF00.toInt(), LinkUpTheme.accentSoft)
        assertEquals(0xFF000000.toInt(), LinkUpTheme.onAccent)
        assertEquals(0xFFE24CF8.toInt(), LinkUpTheme.violet)
        assertEquals(0x29E24CF8.toInt(), LinkUpTheme.violetSoft)
        assertEquals(0x1FDF0BF6.toInt(), LinkUpTheme.violetGlow)
        assertEquals(0xFFFF6A60.toInt(), LinkUpTheme.alert)
        assertEquals(0x29FF6A60.toInt(), LinkUpTheme.alertSoft)
    }
}
