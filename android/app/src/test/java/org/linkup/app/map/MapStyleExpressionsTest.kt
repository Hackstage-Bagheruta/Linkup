package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * BUG MAP-LABELS 4b18ff82, found on device (SM-A366B) by MAP6-DEVICE:
 *
 * ```
 * E/Mbgl [JNI]: Error setting property: icon-allow-overlap [2]: Branch labels must be numbers or strings.
 * E/Mbgl [JNI]: Error setting property: circle-color [2]: Branch labels must be numbers or strings.
 * ```
 *
 * Two separate MapLibre Native constraints, and the first device attempt at this bug only fixed one of
 * them:
 *  1. a `match` LABEL must be a number or a string, so a boolean property cannot be switched on with
 *     `match` — that is what broke `circle-color`;
 *  2. `icon-allow-overlap` is NOT data-driven at all, so replacing `match` with `==` there just swaps
 *     the error for "data expressions not supported". The only legal form is a literal on the layer,
 *     which is why the stage rule is a pair of complementary FILTERS over two layers.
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

    /** Walks a serialized expression and fails on any `get` of a property (i.e. a data expression). */
    private fun assertNoPropertyAccess(node: Any?) {
        if (node !is Array<*>) return
        val arr = node as Array<Any?>
        assertTrue(
            "'${arr.joinToString()}' reads a feature property; icon-allow-overlap is not data-driven",
            arr.firstOrNull() != "get",
        )
        arr.forEach { assertNoPropertyAccess(it) }
    }

    private fun operators(node: Any?, acc: MutableList<String> = mutableListOf()): List<String> {
        if (node !is Array<*>) return acc
        val arr = node as Array<Any?>
        (arr.firstOrNull() as? String)?.let { acc.add(it) }
        arr.forEach { operators(it, acc) }
        return acc
    }

    @Test
    fun stageLabelFilterSelectsLabelledStages() {
        val array = MapStyleExpressions.stageLabelFilter().toArray()

        assertEquals("all", array[0])
        assertEquals("==", (array[1] as Array<*>)[0])
        assertEquals("has_label", ((array[1] as Array<*>)[1] as Array<*>)[1])
        assertEquals("==", (array[2] as Array<*>)[0])
        assertEquals("is_stage", ((array[2] as Array<*>)[1] as Array<*>)[1])
        assertEquals(true, (array[2] as Array<*>)[2])
        assertTrue("must not build a match node: ${array.joinToString()}", "match" !in operators(array))
        assertNoBooleanMatchLabels(array)
    }

    @Test
    fun poiLabelFilterIsTheComplementOfTheStageFilter() {
        val stage = MapStyleExpressions.stageLabelFilter().toArray()
        val poi = MapStyleExpressions.poiLabelFilter().toArray()

        assertEquals("all", poi[0])
        assertEquals("==", (poi[1] as Array<*>)[0])
        assertEquals("has_label", ((poi[1] as Array<*>)[1] as Array<*>)[1])
        // The complement uses != so a feature without `is_stage` still draws its label, like the old
        // match(is_stage, false, stop(true, true)) fallback did.
        assertEquals("!=", (poi[2] as Array<*>)[0])
        assertEquals("is_stage", ((poi[2] as Array<*>)[1] as Array<*>)[1])
        assertEquals(true, (poi[2] as Array<*>)[2])
        assertTrue("filters must be complementary", (stage[2] as Array<*>)[0] != (poi[2] as Array<*>)[0])
        assertTrue("must not build a match node: ${poi.joinToString()}", "match" !in operators(poi))
        assertNoBooleanMatchLabels(poi)
    }

    @Test
    fun reportsDotColorKeepsAmberAndEscalatedRedWithoutMatch() {
        val array = MapStyleExpressions.reportsDotColor().toArray()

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

    /**
     * Regression guard for the constraint the first attempt at this bug missed: `icon-allow-overlap`
     * (and `icon-ignore-placement`) must be a LITERAL on the layer. A `match` there logs "Branch labels
     * must be numbers or strings"; an `==` there logs "data expressions not supported". Both are E/Mbgl
     * and both silently drop the rule.
     */
    @Test
    fun allowOverlapIsOnlyEverALiteralInFestivalMapView() {
        val source = locateFestivalMapView()
        assertNotNull(
            "FestivalMapView.kt not reachable from the test working dir; source guard must fail instead of skipping (BUGHUNT-5 T3)",
            source,
        )
        val text = source!!.readText()

        for (property in listOf("iconAllowOverlap", "iconIgnorePlacement")) {
            val args = callArguments(text, property)
            assertTrue("no $property call found; the guard would be vacuous", args.isNotEmpty())
            for (arg in args) {
                assertTrue(
                    "$property($arg) reads a property or builds an expression; MapLibre rejects data " +
                        "expressions there (MAP-LABELS 4b18ff82)",
                    arg == "true" || arg == "false",
                )
            }
        }
    }

    /**
     * Argument text of every `name(...)` call, matched by scanning balanced parentheses so a nested or
     * multi-line argument is captured whole instead of being truncated at the first `)`.
     */
    private fun callArguments(text: String, name: String): List<String> {
        val out = mutableListOf<String>()
        var from = 0
        while (true) {
            val at = text.indexOf("$name(", from)
            if (at < 0) return out
            var i = at + name.length + 1
            var depth = 1
            val start = i
            while (i < text.length && depth > 0) {
                when (text[i]) {
                    '(' -> depth++
                    ')' -> depth--
                }
                i++
            }
            out.add(text.substring(start, (i - 1).coerceAtLeast(start)).trim())
            from = i
        }
    }

    /** Walks up from the test working dir to the module source, tolerating a different CI layout. */
    private fun locateFestivalMapView(): File? {
        val rel = "src/main/java/org/linkup/app/map/FestivalMapView.kt"
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(4) {
            val candidate = dir?.resolve(rel)
            if (candidate != null && candidate.isFile) return candidate
            dir = dir?.parentFile
        }
        return null
    }
}
