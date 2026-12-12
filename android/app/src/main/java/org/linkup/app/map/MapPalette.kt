package org.linkup.app.map

/**
 * Shared MAP-v1 palette & camera defaults locked across iOS (MAP-3) and Android (MAP-4).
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
