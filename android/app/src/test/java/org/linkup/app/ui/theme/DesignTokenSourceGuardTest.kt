package org.linkup.app.ui.theme

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * REDESIGN-3 (5c9b760d) source guard: **no colour literals outside the token files of record.**
 *
 * `docs/design/tokens.md` is the single source of truth and Android mirrors it in three files:
 *  - `ui/theme/LinkUpTheme.kt` — colours, surfaces, text emphasis, scrims, QR inks;
 *  - `ui/theme/CrowdScale.kt`   — the CROWD-COLORS data scale (`crowd0..4`);
 *  - `map/MapPalette.kt`        — the MAP-v1 map/marker palette (tokens.md has no map section, and
 *    iOS `FestivalMapData.swift` carries the same hex values).
 *
 * Every other file that paints UI (MainActivity, the `ui`, `map` and `widget` packages, debug tools) has to
 * read those values instead of inlining a hex, `Color.parseColor("#…")`, `Color.argb(…)` or an
 * `android.graphics.Color` constant, so a palette change lands in one place and cannot drift.
 *
 * The scan is a plain text walk (like `MapStyleExpressionsTest`'s source check and
 * `ReleaseOrganizerKeyTest`), which keeps it cheap and independent of Robolectric.
 */
class DesignTokenSourceGuardTest {

    /** The only files allowed to name a colour value. */
    private val tokenFiles = setOf("LinkUpTheme.kt", "CrowdScale.kt", "MapPalette.kt")

    /** Files (relative to `org/linkup/app/`) whose colours must come from the token files. */
    private fun isInScope(relPath: String): Boolean {
        val path = relPath.replace(File.separatorChar, '/')
        if (path.endsWith("MainActivity.kt")) return true
        if (path.startsWith("ui/") || path.startsWith("map/") || path.startsWith("widget/")) return true
        return false
    }

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        return dir
    }

    private fun packageRoots(): List<File> = listOf("src/main/java/org/linkup/app", "src/debug/java/org/linkup/app")
        .map { File(moduleDir(), it) }
        .filter { it.isDirectory }

    /** Every `.kt` under the package roots, as (path relative to `org/linkup/app/`, file). */
    private fun packageFiles(): List<Pair<String, File>> = packageRoots().flatMap { root ->
        root.walkTopDown()
            .filter { it.isFile && it.extension == "kt" }
            .map { it.relativeTo(root).path.replace(File.separatorChar, '/') to it }
            .toList()
    }

    private fun scopedFiles(): List<Pair<String, File>> =
        packageFiles().filter { (rel, file) -> isInScope(rel) && file.name !in tokenFiles }

    /** A colour literal that must not appear in a scoped file. */
    private val offenders = listOf(
        Regex("""Color\.parseColor\s*\("""),
        Regex("""Color\.argb\s*\("""),
        Regex("""Color\.rgb\s*\("""),
        Regex("""Color\.(WHITE|BLACK|RED|GREEN|BLUE|YELLOW|CYAN|MAGENTA|GRAY|LTGRAY|DKGRAY|HOLO_[A-Z_]+)\b"""),
        Regex("""0x[0-9A-Fa-f]{8}"""),
        Regex("""0x[0-9A-Fa-f]{6}\b"""),
        Regex("""#[0-9A-Fa-f]{6}"""),
    )

    /** `Color.TRANSPARENT` is "no fill", not a colour value, so it stays legal. */
    private fun lineOffends(line: String): Boolean {
        if (line.trimStart().startsWith("//") || line.trimStart().startsWith("*")) return false
        val scrubbed = line.replace("Color.TRANSPARENT", "")
        return offenders.any { it.containsMatchIn(scrubbed) }
    }

    @Test
    fun noColourLiteralsOutsideTheTokenFiles() {
        val files = scopedFiles()
        assertTrue(
            "source guard found no UI sources to scan; check the working directory",
            files.size >= 8,
        )
        val violations = mutableListOf<String>()
        for ((rel, file) in files) {
            file.readLines().forEachIndexed { index, line ->
                if (lineOffends(line)) violations.add("$rel:${index + 1}: ${line.trim()}")
            }
        }
        if (violations.isNotEmpty()) {
            fail(
                "hardcoded colour outside ${tokenFiles.sorted()} (use LinkUpTheme / CrowdScale / " +
                    "MapPalette, tokens.md):\n" + violations.joinToString("\n"),
            )
        }
    }

    @Test
    fun guardActuallyCatchesHardcodedColours() {
        // Teeth check: the scanner must flag every shape of literal it claims to ban, otherwise this
        // test file would happily pass on a regression.
        assertTrue(lineOffends("""paint.color = Color.parseColor("#00FF00")"""))
        assertTrue(lineOffends("paint.color = Color.argb(210, 44, 44, 46)"))
        assertTrue(lineOffends("setTextColor(Color.WHITE)"))
        assertTrue(lineOffends("val accent: Int = 0xFF00FF00.toInt()"))
        assertTrue(lineOffends("val pink = 0xE24CF8"))
        assertTrue(lineOffends("""val hex = "#E24CF8""""))
        // And must not flag token reads or a transparent fill.
        assertEquals(false, lineOffends("setTextColor(LinkUpTheme.textPrimary)"))
        assertEquals(false, lineOffends("background = rounded(Color.TRANSPARENT, 22)"))
        assertEquals(false, lineOffends("// #00FF00 in a comment is documentation, not a colour"))
    }

    @Test
    fun tokenFilesOfRecordExist() {
        val root = moduleDir()
        val expected = mapOf(
            "src/main/java/org/linkup/app/ui/theme/LinkUpTheme.kt" to "LinkUpTheme",
            "src/main/java/org/linkup/app/ui/theme/CrowdScale.kt" to "CrowdScale",
            "src/main/java/org/linkup/app/map/MapPalette.kt" to "MapPalette",
        )
        for ((path, name) in expected) {
            val file = File(root, path)
            assertTrue("$path is missing", file.isFile)
            assertTrue("$path must define object $name", file.readText().contains("object $name"))
        }
        // The guard is only meaningful while those three are the only holders of hex values.
        // Only UI sources are in scope: protocol/crypto files carry 8-digit numeric constants
        // (e.g. `0xffffffffL`), which are bit patterns, not colours.
        val hexHolders = packageFiles()
            .filter { (rel, file) -> isInScope(rel) || file.name in tokenFiles }
            .filter { (_, file) -> file.readLines().any { lineOffends(it) } }
            .map { (_, file) -> file.name }
            .toSet()
        assertEquals(
            "colour values may only live in $tokenFiles, found: ${hexHolders.sorted()}",
            tokenFiles,
            hexHolders,
        )
    }
}
