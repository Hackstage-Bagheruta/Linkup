package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * BUG MAP-LABELS 4b18ff82: MapLibre Native rejects boolean `match` labels ("Branch labels must be
 * numbers or strings"), which silently dropped the stage-label allow-overlap rule and the escalated
 * report-dot colour. Both expressions are built from boolean feature properties, so they must not
 * use `match`.
 */
class MapStyleExpressionsTest {

    /** Walks a serialized expression and fails on any `match` node carrying a boolean label. */
    private fun assertNoBooleanMatchLabels(node: Any?) {
        if (node !is Array<*>) return
        val arr = node as Array<Any?>
        if (arr.size >= 5 && arr[0] == "match") {
            // ["match", input, label1, output1, ..., fallback]: labels sit at 2, 4, 6 ...
            var i = 2
            while (i <= arr.size - 2) {
                val label = arr[i]
                assertTrue(
                    "boolean match label '$label' in '${arr.joinToString()}'; " +
                        "MapLibre only accepts number or string labels",
                    label is Number || label is String,
                )
                i += 2
            }
        }
        arr.forEach { assertNoBooleanMatchLabels(it) }
    }

    private fun operators(node: Any?, acc: MutableList<String> = mutableListOf()): List<String> {
        if (node !is Array<*>) return acc
        val arr = node as Array<Any?>
        (arr.firstOrNull() as? String)?.let { acc.add(it) }
        arr.forEach { operators(it, acc) }
        return acc
    }

    @Test
    fun stageLabelAllowOverlapComparesTheStagePropertyWithoutMatch() {
        val expr = MapStyleExpressions.stageLabelAllowOverlap()
        val array = expr.toArray()

        assertEquals("==", array[0])
        assertEquals("is_stage", (array[1] as Array<*>)[1])
        assertEquals(true, array[2])
        assertTrue("must not build a match node: ${array.joinToString()}", "match" !in operators(array))
        assertNoBooleanMatchLabels(array)
    }

    @Test
    fun reportsDotColorKeepsAmberAndEscalatedRedWithoutMatch() {
        val expr = MapStyleExpressions.reportsDotColor()
        val array = expr.toArray()

        assertEquals("case", array[0])
        val condition = array[1] as Array<*>
        assertEquals("==", condition[0])
        assertEquals("escalated", (condition[1] as Array<*>)[1])
        assertEquals(true, condition[2])
        assertEquals(MapStyleExpressions.REPORTS_DOT_ESCALATED_HEX, array[2])
        assertEquals(MapStyleExpressions.REPORTS_DOT_DEFAULT_HEX, array[3])
        assertTrue("must not build a match node: ${array.joinToString()}", "match" !in operators(array))
        assertNoBooleanMatchLabels(array)
    }
}
