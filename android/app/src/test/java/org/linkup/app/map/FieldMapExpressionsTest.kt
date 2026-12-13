package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/**
 * FIELD-MAP (`4e3dc1fd`) / MAP6-DEVICE: regression net for the two device errors seen when opening the
 * map on main —
 *
 * ```
 * E/Mbgl [JNI]: Error setting property: icon-allow-overlap [2]: Branch labels must be numbers or strings.
 * E/Mbgl [JNI]: Error setting property: circle-color [2]: Branch labels must be numbers or strings.
 * ```
 *
 * The root cause was a **boolean used as a `match` LABEL** (the "match" label being fed into an
 * `Expression.stop(...)` where MapLibre expects a number or string), plus `icon-allow-overlap` being
 * asked to be data-driven when it cannot be. Both were fixed in the style code by `f759131` and
 * `b636af7`; this class pins the **serialised** form of the expressions so the shape cannot come back
 * without a test failing. It asserts the JSON text MapLibre actually parses, not the builder calls,
 * because that is the only thing the runtime sees.
 *
 * `icon-allow-overlap`: the valid form is a layer-level LITERAL (an expression there logs
 * "data expressions not supported"), so it is asserted through the layer property plus a package-wide
 * scan for the exact shapes that used to throw.
 */
class FieldMapExpressionsTest {

    /** Deterministic JSON for the array MapLibre parses (`Expression.toArray()`), no JSON dep needed. */
    private fun json(node: Any?): String = when (node) {
        null -> "null"
        is Array<*> -> node.joinToString(separator = ",", prefix = "[", postfix = "]") { json(it) }
        is List<*> -> node.joinToString(separator = ",", prefix = "[", postfix = "]") { json(it) }
        is String -> "\"" + node.replace("\\", "\\\\").replace("\"", "\\\"") + "\""
        is Number, is Boolean -> node.toString()
        else -> "\"" + node.toString() + "\""
    }

    private fun jsonOf(expression: org.maplibre.android.style.expressions.Expression): String =
        json(expression.toArray())

    // --- circle-color: the layer that was rejected with "Branch labels must be numbers or strings" ---

    @Test
    fun reportsCircleColorSerialisesAsACaseExpressionNotAMatch() {
        assertEquals(
            "circle-color must be a `case` over a boolean comparison: a `match` on the boolean " +
                "`escalated` property is exactly what MapLibre rejects",
            "[\"case\",[\"==\",[\"get\",\"escalated\"],true]," +
                "\"${MapStyleExpressions.REPORTS_DOT_ESCALATED_HEX}\"," +
                "\"${MapStyleExpressions.REPORTS_DOT_DEFAULT_HEX}\"]",
            jsonOf(MapStyleExpressions.reportsDotColor()),
        )
    }

    @Test
    fun reportsCircleColorCarriesTheTwoPaletteTokens() {
        assertEquals(MapPalette.REPORT_ALERT_HEX, MapStyleExpressions.REPORTS_DOT_ESCALATED_HEX)
        assertEquals(MapPalette.REPORT_DOT_HEX, MapStyleExpressions.REPORTS_DOT_DEFAULT_HEX)
    }

    // --- icon-allow-overlap: expressed as two filters + a literal, never as an expression ---

    @Test
    fun stageLabelFilterSerialisesToBooleanComparisons() {
        assertEquals(
            "[\"all\",[\"==\",[\"get\",\"has_label\"],true],[\"==\",[\"get\",\"is_stage\"],true]]",
            jsonOf(MapStyleExpressions.stageLabelFilter()),
        )
    }

    @Test
    fun poiLabelFilterSerialisesToTheComplement() {
        assertEquals(
            "[\"all\",[\"==\",[\"get\",\"has_label\"],true],[\"!=\",[\"get\",\"is_stage\"],true]]",
            jsonOf(MapStyleExpressions.poiLabelFilter()),
        )
    }

    @Test
    fun noLabelExpressionContainsAMatchNode() {
        // A `match` anywhere in these two filters is the bug: its labels would have to be numbers or
        // strings, and both filters switch on booleans.
        for ((name, expression) in listOf(
            "stageLabelFilter" to MapStyleExpressions.stageLabelFilter(),
            "poiLabelFilter" to MapStyleExpressions.poiLabelFilter(),
            "reportsDotColor" to MapStyleExpressions.reportsDotColor(),
        )) {
            val text = jsonOf(expression)
            assertTrue("$name builds a match node: $text", !text.contains("\"match\""))
        }
    }

    // --- package-wide scan for the exact shapes the device rejected ---

    @Test
    fun mapStyleSourcesNeverFeedABooleanIntoAMatchLabel() {
        val files = mapStyleSources()
        assumeTrue("map sources not reachable from the test working dir", files.isNotEmpty())
        val forbidden = listOf(
            "stop(true" to "a boolean match label (\"Branch labels must be numbers or strings\")",
            "stop(false" to "a boolean match label (\"Branch labels must be numbers or strings\")",
            "iconAllowOverlap(Expression" to "a data-driven icon-allow-overlap (\"data expressions not supported\")",
            "iconIgnorePlacement(Expression" to "a data-driven icon-ignore-placement (\"data expressions not supported\")",
            "circleColor(Expression.match" to "a match-based circle-color over a boolean property",
        )
        for (file in files) {
            // Comments are stripped first: the KDoc in MapStyleExpressions.kt *documents* the old
            // `stop(true, true)` form, and matching prose would make this guard cry wolf.
            val text = stripComments(file.readText())
            for ((needle, why) in forbidden) {
                assertTrue(
                    "${file.name} contains `$needle` — $why (MAP6-DEVICE / MAP-LABELS 4b18ff82)",
                    !text.contains(needle),
                )
            }
        }
    }

    @Test
    fun allowOverlapIsOnlyEverALiteralInTheMapSources() {
        val files = mapStyleSources()
        assumeTrue("map sources not reachable from the test working dir", files.isNotEmpty())
        var calls = 0
        for (file in files) {
            for (arg in callArguments(file.readText(), "iconAllowOverlap")) {
                calls += 1
                assertTrue(
                    "${file.name}: iconAllowOverlap($arg) must be the literal true/false",
                    arg == "true" || arg == "false",
                )
            }
        }
        assertTrue("no iconAllowOverlap call found; the guard would be vacuous", calls > 0)
    }

    /** Removes `// line` and block comments so documentation of the old bug cannot trip the scan. */
    private fun stripComments(text: String): String {
        val out = StringBuilder(text.length)
        var i = 0
        while (i < text.length) {
            val c = text[i]
            val next = if (i + 1 < text.length) text[i + 1] else '\u0000'
            when {
                c == '/' && next == '/' -> {
                    while (i < text.length && text[i] != '\n') i++
                }
                c == '/' && next == '*' -> {
                    i += 2
                    while (i + 1 < text.length && !(text[i] == '*' && text[i + 1] == '/')) i++
                    i = (i + 2).coerceAtMost(text.length)
                }
                c == '"' -> {
                    // Keep string literals verbatim; they can contain "//" or "/*".
                    out.append(c)
                    i++
                    while (i < text.length && text[i] != '"') {
                        if (text[i] == '\\' && i + 1 < text.length) {
                            out.append(text[i])
                            i++
                        }
                        out.append(text[i])
                        i++
                    }
                    if (i < text.length) {
                        out.append(text[i])
                        i++
                    }
                }
                else -> {
                    out.append(c)
                    i++
                }
            }
        }
        return out.toString()
    }

    /** Every `.kt` under the map package, or empty when the working dir is not the module root. */
    private fun mapStyleSources(): List<File> {
        val rel = "src/main/java/org/linkup/app/map"
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(4) {
            val candidate = dir?.resolve(rel)
            if (candidate != null && candidate.isDirectory) {
                return candidate.listFiles { f -> f.isFile && f.name.endsWith(".kt") }?.toList().orEmpty()
            }
            dir = dir?.parentFile
        }
        return emptyList()
    }

    /** Argument text of every `name(...)` call, balanced so nested/multi-line args are captured whole. */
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
}
