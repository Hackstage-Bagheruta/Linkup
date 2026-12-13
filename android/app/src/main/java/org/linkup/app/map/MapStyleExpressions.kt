package org.linkup.app.map

import org.maplibre.android.style.expressions.Expression

/**
 * Style expressions for festival layers driven by boolean GeoJSON properties.
 *
 * Two MapLibre Native constraints drive this file (both found on device, MAP-LABELS 4b18ff82):
 *  - A `match` LABEL must be a number or a string, so a boolean feature property can never be switched
 *    on with `match` ("Branch labels must be numbers or strings"). Boolean properties use `==` / `!=`,
 *    and paints use `case`.
 *  - `icon-allow-overlap` is NOT a data-driven layout property: any `get` / `==` expression there is
 *    rejected with "data expressions not supported" (the `match` form failed with the label error
 *    first, so the original code never got that far). Per-feature overlap therefore cannot be an
 *    expression at all — it is expressed by splitting the labels over two layers with a LITERAL
 *    allow-overlap and complementary filters, which is why the stage rule lives in
 *    [stageLabelFilter] / [poiLabelFilter] rather than in an allow-overlap expression.
 */
internal object MapStyleExpressions {

    /** Escalated report dot: alert red. The value lives in [MapPalette] (REDESIGN-3). */
    const val REPORTS_DOT_ESCALATED_HEX = MapPalette.REPORT_ALERT_HEX

    /** Normal report dot: the `crowd3` amber. The value lives in [MapPalette] (REDESIGN-3). */
    const val REPORTS_DOT_DEFAULT_HEX = MapPalette.REPORT_DOT_HEX

    /** Stage labels: the layer sets `icon-allow-overlap = true`, so these always draw on top. */
    fun stageLabelFilter(): Expression =
        Expression.all(
            Expression.eq(Expression.get("has_label"), Expression.literal(true)),
            Expression.eq(Expression.get("is_stage"), Expression.literal(true)),
        )

    /**
     * Every other label: the layer sets `icon-allow-overlap = false`, so these take part in collision
     * detection. `!=` (not `not(==)`) is used so a feature without `is_stage` still matches, exactly as
     * the old `match(is_stage, false, stop(true, true))` fallback did.
     */
    fun poiLabelFilter(): Expression =
        Expression.all(
            Expression.eq(Expression.get("has_label"), Expression.literal(true)),
            Expression.neq(Expression.get("is_stage"), Expression.literal(true)),
        )

    /** Escalated reports get the alert red, everything else the amber dot (paint may be data-driven). */
    fun reportsDotColor(): Expression =
        Expression.switchCase(
            Expression.eq(Expression.get("escalated"), Expression.literal(true)),
            Expression.literal(REPORTS_DOT_ESCALATED_HEX),
            Expression.literal(REPORTS_DOT_DEFAULT_HEX),
        )
}
