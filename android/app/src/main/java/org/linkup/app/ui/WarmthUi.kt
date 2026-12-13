package org.linkup.app.ui

import org.linkup.app.protocol.Trend
import org.linkup.app.protocol.WarmthLevel
import org.linkup.app.ui.theme.LinkUpTheme

/**
 * FIND-WARMTH presentation (pure Kotlin: no Android types, no resources).
 *
 * The warmth LEVEL by distance is the Find screen's main state. iOS copy and the red -> blue
 * scale are mirrored here title-for-title. The trend arrow is strictly secondary and is `null`
 * unless the model produced one after its 6 s warm-up.
 *
 * Colour values are tokens in [LinkUpTheme] (`warmth*`, tokens.md §1d) — this file names no hex,
 * which is what DesignTokenSourceGuardTest enforces for every UI source.
 */
object WarmthUi {
    const val LABEL_VERY_HOT = "Very hot"
    const val LABEL_HOT = "Hot"
    const val LABEL_WARM = "Warm"
    const val LABEL_COOL = "Cool"
    const val LABEL_COLD = "Cold"
    const val LABEL_SEARCHING = "Searching\u2026"

    /** Headline level title; `null` is the honest "no estimate yet" state, never a false Cold. */
    fun label(level: WarmthLevel?): String = when (level) {
        WarmthLevel.VERY_HOT -> LABEL_VERY_HOT
        WarmthLevel.HOT -> LABEL_HOT
        WarmthLevel.WARM -> LABEL_WARM
        WarmthLevel.COOL -> LABEL_COOL
        WarmthLevel.COLD -> LABEL_COLD
        null -> LABEL_SEARCHING
    }

    /** Level colour, or `null` before the first distance estimate (caller uses its text colour). */
    fun color(level: WarmthLevel?): Int? = when (level) {
        WarmthLevel.VERY_HOT -> LinkUpTheme.warmthVeryHot
        WarmthLevel.HOT -> LinkUpTheme.warmthHot
        WarmthLevel.WARM -> LinkUpTheme.warmthWarm
        WarmthLevel.COOL -> LinkUpTheme.warmthCool
        WarmthLevel.COLD -> LinkUpTheme.warmthCold
        null -> null
    }

    /** Secondary arrow: down = closer, up = farther. Never a headline; `null` when no trend. */
    fun trendArrow(trend: Trend?): String? = when (trend) {
        Trend.CLOSER -> "\u2193"
        Trend.FARTHER -> "\u2191"
        Trend.NONE, null -> null
    }

    /** Accessibility copy for the secondary trend arrow. */
    fun trendDescription(trend: Trend?): String? = when (trend) {
        Trend.CLOSER -> "Getting closer"
        Trend.FARTHER -> "Getting farther"
        Trend.NONE, null -> null
    }
}
