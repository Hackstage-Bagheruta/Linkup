package org.linkup.app.map

import org.maplibre.android.style.expressions.Expression

/**
 * Style expressions for festival layers driven by boolean GeoJSON properties.
 *
 * MapLibre Native rejects boolean `match` labels ("Branch labels must be numbers or strings"), so
 * boolean feature properties are evaluated with `==` / `case` instead of `match`.
 */
internal object MapStyleExpressions {

    /** Escalated report dot, same red as the previous match output. */
    const val REPORTS_DOT_ESCALATED_HEX = "#FF453A"

    /** Normal report dot, same amber as the previous match fallback. */
    const val REPORTS_DOT_DEFAULT_HEX = "#FF9F1C"

    /** Stage labels always draw on top; other POI labels take part in collision detection. */
    fun stageLabelAllowOverlap(): Expression =
        Expression.eq(Expression.get("is_stage"), true)

    /** Escalated reports get the alert red, everything else the amber dot. */
    fun reportsDotColor(): Expression =
        Expression.switchCase(
            Expression.eq(Expression.get("escalated"), true),
            Expression.literal(REPORTS_DOT_ESCALATED_HEX),
            Expression.literal(REPORTS_DOT_DEFAULT_HEX),
        )
}
