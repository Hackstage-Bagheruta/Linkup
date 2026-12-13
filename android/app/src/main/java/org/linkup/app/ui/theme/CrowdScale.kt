package org.linkup.app.ui.theme

/**
 * CROWD-COLORS (ad291f0f): traffic-light data scale for the organizer crowd level (0–4) and queue times.
 * Tokens `crowd0..4` in docs/design/tokens.md §1c; parity with iOS `CrowdScale`.
 * Data scale only: never for buttons or brand. Pure ARGB ints so it is unit-testable on the JVM.
 */
object CrowdScale {
    /** `crowd0` / `crowd1` #00FF00 (accent green): Quiet / Easy. */
    const val GREEN: Int = 0xFF00FF00.toInt()
    /** `crowd2` #FFE14D: Busy. */
    const val YELLOW: Int = 0xFFFFE14D.toInt()
    /** `crowd3` #FF9F1C: Crowded. */
    const val ORANGE: Int = 0xFFFF9F1C.toInt()
    /** `crowd4` #FF3B30: Packed. */
    const val RED: Int = 0xFFFF3B30.toInt()

    /** Organizer crowd levels are 0..4; anything else is clamped. */
    fun clampedLevel(level: Int): Int = level.coerceIn(0, 4)

    /** Colour of every lit meter segment for [level] (all lit segments share the current level's colour). */
    fun colorForLevel(level: Int): Int = when (clampedLevel(level)) {
        0, 1 -> GREEN
        2 -> YELLOW
        3 -> ORANGE
        else -> RED
    }

    /** Plain-word label for [level]. */
    fun labelForLevel(level: Int): String = when (clampedLevel(level)) {
        0 -> "Quiet"
        1 -> "Easy"
        2 -> "Busy"
        3 -> "Crowded"
        else -> "Packed"
    }

    /** Queue time colour: < 5 min green, 5–14 yellow, 15–29 orange, >= 30 red. */
    fun colorForQueueMinutes(minutes: Int): Int = when {
        minutes < 5 -> GREEN
        minutes < 15 -> YELLOW
        minutes < 30 -> ORANGE
        else -> RED
    }
}
