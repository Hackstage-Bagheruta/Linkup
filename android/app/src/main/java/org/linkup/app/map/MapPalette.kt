package org.linkup.app.map

/**
 * Shared MAP-v1 palette & camera defaults locked across iOS (MAP-3) and Android (MAP-4).
 *
 * This object is the **token file of record for the map layer**: docs/design/tokens.md has no map
 * section, and `ios/LinkUp/Map/FestivalMapData.swift` (`FestivalMapPalette`) carries the same hex
 * values, so a value change has to land on both platforms in the same change (REDESIGN-3).
 * Views must not inline map colours: take them from here via [colorOf] for paints, or the `*_HEX`
 * constants for the MapLibre style JSON.
 */
object MapPalette {
    const val DEFAULT_PITCH_DEG = 55.0
    const val FLAT_PITCH_DEG = 0.0
    const val EXTRUSION_OPACITY = 0.88f

    const val BG_DARK_HEX = "#111318"
    const val BG_LIGHT_HEX = "#F2F2F7"

    const val AREA_DARK_HEX = "#1E2430"
    const val AREA_LIGHT_HEX = "#E5E5EA"

    const val STAGE_HEX = "#0A84FF"
    const val TENT_HEX = "#5E5CE6"
    const val BAR_HEX = "#FF9F0A"
    const val FOOD_HEX = "#FF6B35"
    const val WC_HEX = "#30D158"
    const val MEDICAL_HEX = "#FF453A"
    const val INFO_HEX = "#64D2FF"
    const val CHARGING_HEX = "#FFD60A"
    const val WATER_HEX = "#32ADE6"
    const val ENTRANCE_HEX = "#34C759"
    const val EXIT_HEX = "#FF3B30"
    const val CAMPING_HEX = "#2C6E49"
    const val FENCE_HEX = "#8E8E93"
    const val PATH_HEX = "#636366"
    const val FALLBACK_HEX = "#8E8E93"

    const val OWN_LOCATION_HEX = "#0A84FF"

    // --- Map chrome & marker inks (REDESIGN-3): drawn over the map, so they live with the map palette ---
    /** Marker / label stroke on the dark basemap. */
    const val INK_ON_DARK_HEX = "#FFFFFF"
    /** Ink drawn on a light glyph plate; same value as [BG_DARK_HEX], different role. */
    const val INK_ON_LIGHT_HEX = "#111318"
    /** Map label ink on the dark basemap. */
    const val LABEL_INK_DARK_HEX = "#F5F7FA"
    /** Muted secondary label ink on the dark / light basemap. */
    const val LABEL_MUTED_DARK_HEX = "#D1D5DB"
    const val LABEL_MUTED_LIGHT_HEX = "#1F2937"
    /** Report CTA stroke while a fresh fix exists (lighter orange over `crowd3`). */
    const val REPORT_STROKE_HEX = "#FFB347"
    /** Crowd-heatmap fill for a zone with no current data (legend swatch uses the same grey). */
    const val HEAT_UNKNOWN_HEX = "#808080"
    /** Report dot while open (= `crowd3` #FF9F1C, tokens.md §1c). */
    const val REPORT_DOT_HEX = "#FF9F1C"
    /** Escalated report dot (= alert red; same value as [MEET_PIN_HEX]). */
    const val REPORT_ALERT_HEX = "#FF453A"

    /** Same value as [BG_DARK_HEX], used when the map needs pure black (strokes / shadows). */
    const val SHADOW_HEX = "#000000"
    /** Map control pill fill on the dark basemap (`setColor` scrim, not a venue colour). */
    const val CONTROL_FILL_DARK_HEX = "#1C202A"
    /** Plate behind a map glyph/badge on the dark basemap. */
    const val GLYPH_PLATE_DARK_HEX = "#161A23"
    /** Meeting-point pin + halo (alert red, MAP-1 meet layer). */
    const val MEET_PIN_HEX = "#FF453A"

    /** `#RRGGBB` for a MapLibre style property, from an ARGB int (token / CrowdScale colours). */
    fun hexOf(argb: Int): String = String.format("#%06X", argb and 0xFFFFFF)

    /** The one place a MAP-v1 hex string becomes an ARGB int for a `Paint` / drawable. */
    fun colorOf(hex: String): Int = android.graphics.Color.parseColor(hex)

    /**
     * The same hex at [alpha] (0..1), for the translucent map chrome (attribution bar, legend,
     * control pills) drawn over the basemap. Keeps those scrims out of the views.
     */
    fun scrimOver(hex: String, alpha: Float): Int {
        val color = android.graphics.Color.parseColor(hex)
        val a = (alpha.coerceIn(0f, 1f) * 255f + 0.5f).toInt()
        return (color and 0x00FFFFFF) or (a shl 24)
    }

    fun backgroundHex(darkMode: Boolean): String = if (darkMode) BG_DARK_HEX else BG_LIGHT_HEX

    fun areaHex(darkMode: Boolean): String = if (darkMode) AREA_DARK_HEX else AREA_LIGHT_HEX

    fun hexForKind(kind: String, darkMode: Boolean = true): String = when (kind) {
        "stage" -> STAGE_HEX
        "tent" -> TENT_HEX
        "bar" -> BAR_HEX
        "food" -> FOOD_HEX
        "wc" -> WC_HEX
        "medical" -> MEDICAL_HEX
        "info" -> INFO_HEX
        "charging" -> CHARGING_HEX
        "water" -> WATER_HEX
        "entrance" -> ENTRANCE_HEX
        "exit" -> EXIT_HEX
        "camping" -> CAMPING_HEX
        "area" -> areaHex(darkMode)
        "fence" -> FENCE_HEX
        "path" -> PATH_HEX
        else -> FALLBACK_HEX
    }

    fun shortGlyphForKind(kind: String): String = when (kind) {
        "stage" -> "\u266B"
        "tent" -> "\u25B2"
        "bar" -> "B"
        "food" -> "F"
        "wc" -> "WC"
        "medical" -> "+"
        "info" -> "i"
        "charging" -> "\u26A1"
        "water" -> "\uD83D\uDCA7"
        "entrance" -> "IN"
        "exit" -> "EX"
        "camping" -> "C"
        else -> "\u2022"
    }

    fun humanKindLabel(kind: String): String = when (kind) {
        "stage" -> "Stage"
        "tent" -> "Tent"
        "bar" -> "Bar"
        "food" -> "Food"
        "wc" -> "Restrooms"
        "medical" -> "Medical"
        "info" -> "Info"
        "entrance" -> "Entrance"
        "exit" -> "Exit"
        "charging" -> "Charging"
        "water" -> "Water"
        "camping" -> "Camping"
        "area" -> "Festival Area"
        "fence" -> "Perimeter"
        "path" -> "Walkway"
        else -> kind.replaceFirstChar { it.uppercase() }
    }
}
