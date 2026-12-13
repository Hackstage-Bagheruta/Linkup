package org.linkup.app.radar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * RADAR-CAPABILITY-GATE (`7043b388`), follow-up from alex's CONCERN `#9180`.
 *
 * The concern: the capability gate must not hide the **PIN arrow**. With a fresh pin the arrow is
 * this phone's own GPS position → the pin's published coordinates ("own-GPS → pin") and needs no
 * ranging radio at all, so it is out of scope for a gate that exists because a phone cannot measure a
 * direction to *another phone*.
 *
 * The pin code is not on this branch (it lives on `feat/pin-1-android` / `feat/pin-1-arrived-15m`), so
 * a "fresh pin + no UWB/NAN ⇒ arrow present" test would have nothing to assert against here. What IS
 * enforceable on this branch, and is what this file does:
 *
 * 1. [nothingButTheLiveR6OverlayConsultsTheDirectionGate] — a source guard over the main sources: if
 *    any file other than the live r6 Find overlay ever consults [RadarSurface.showDirectionArrow] or
 *    [RangingCapability.directionAvailable], this fails, so a future pin surface cannot silently
 *    inherit the gate.
 * 2. [theSingleCallSiteIsInsideTheLiveOverlayRender] — the policy is consulted exactly once, inside
 *    `MainActivity.updateRadar6FindOverlay`.
 * 3. [theRuleInWordsAndThePinArrowExemption] — the policy's rule stated in words and asserted, with
 *    the PIN-1 v1.1 `#9028` exemption named where a reviewer will read it.
 */
class DirectionGateScopeGuardTest {

    /**
     * The fresh-pin exemption, in the words a reviewer sees when this guard trips. Kept here (and in
     * `radar/RangingCapability.kt`) so the failure explains itself instead of reading as a style nit.
     */
    private val pinExemption = "PIN-1 v1.1 #9028: a fresh-pin arrow is own-GPS -> pin and needs no " +
        "ranging radio, so the pin surface stays EXEMPT from the direction gate instead of inheriting it"

    /** Every main-source file allowed to read the gate, with the reason it is allowed. */
    private val allowedConsultants = mapOf(
        "org/linkup/app/radar/RangingCapability.kt" to
            "the definition site: the tuple, the policy and its documentation",
        "org/linkup/app/ui/ReleaseWording.kt" to
            "chooses the Settings sentence about what this phone can do; it draws no arrow",
        "org/linkup/app/MainActivity.kt" to
            "the live r6 Find overlay (exactly one call site, checked below)",
    )

    private val consultTokens = listOf("showDirectionArrow", "directionAvailable")

    // MARK: - 1. The source guard

    @Test
    fun nothingButTheLiveR6OverlayConsultsTheDirectionGate() {
        val offenders = consultSites()
            .filter { (path, _, _) -> path !in allowedConsultants }
        assertTrue(
            "Only the live r6 Find overlay may consult the direction gate. These sites are out of " +
                "scope — if one of them is a pin surface, leave it exempt: $pinExemption. Offenders: " +
                offenders.joinToString { (path, line, text) -> "$path:$line  ${text.trim()}" },
            offenders.isEmpty(),
        )
    }

    @Test
    fun aPinSurfaceCannotSilentlyInheritTheGate() {
        // Same guard, stated as the concern: a file whose name carries the pin feature must not appear
        // among the consultants unless it was deliberately added to `allowedConsultants` with a reason.
        val pinSites = consultSites().filter { (path, _, _) ->
            Regex("pin", RegexOption.IGNORE_CASE).containsMatchIn(path) && path !in allowedConsultants
        }
        assertTrue(
            "A pin surface consulted the direction gate. $pinExemption. Offending sites: " +
                pinSites.joinToString { (path, line, text) -> "$path:$line  ${text.trim()}" },
            pinSites.isEmpty(),
        )
        // The exemption text itself must name the task, so a reviewer can follow it.
        assertTrue(pinExemption.contains("PIN-1 v1.1 #9028"))
        assertTrue(pinExemption.contains("own-GPS -> pin"))
    }

    // MARK: - 2. Exactly one call site, in the live overlay

    @Test
    fun theSingleCallSiteIsInsideTheLiveOverlayRender() {
        val mainActivity = consultSites().filter { it.first == "org/linkup/app/MainActivity.kt" }
        assertEquals(
            "the policy must be consulted exactly once in MainActivity: " + mainActivity.joinToString(),
            1,
            mainActivity.size,
        )
        val (path, line, _) = mainActivity.single()
        assertEquals("org/linkup/app/MainActivity.kt", path)
        assertEquals(
            "the one consultation must sit in the live r6 Find overlay render. A pin surface is exempt: " +
                pinExemption,
            "updateRadar6FindOverlay",
            enclosingFunction(path, line),
        )
    }

    @Test
    fun theSettingsSentenceIsAlsoChosenOnlyByTheRadarCopyHelper() {
        val copySites = consultSites().filter { it.first == "org/linkup/app/ui/ReleaseWording.kt" }
        assertEquals(
            "ReleaseWording may read the capability only to pick the Settings sentence: " +
                copySites.joinToString(),
            1,
            copySites.size,
        )
        assertEquals("radarRangingDetail", enclosingFunction(copySites.single().first, copySites.single().second))
    }

    // MARK: - 3. The rule, in words

    /**
     * The rule this gate encodes, and its boundary:
     *
     * - The live radar/Find arrow points at ANOTHER phone, so it needs a radio that measures a
     *   direction: UWB. Distance-only sources (Wi-Fi NAN-RTT, BLE channel sounding) show distance and
     *   never an arrow, and a phone with no source at all is not offered the surface.
     * - A fresh-PIN arrow points at a coordinate this phone already knows (its own GPS → the pin), so
     *   it measures nothing over the air and must NOT consult this policy. PIN-1 v1.1 `#9028`; the
     *   source guard above is what keeps that true until the pin branch lands.
     */
    @Test
    fun theRuleInWordsAndThePinArrowExemption() {
        fun capability(vararg sources: RangingSource) =
            RangingCapability(sources = sources.toSet(), apiLevel = 34)

        // Another phone, no direction-measuring radio: no arrow (the CONCERN's "live overlay" case).
        assertFalse(RadarSurfacePolicy.evaluate(capability(RangingSource.WifiNanRtt)).showDirectionArrow)
        assertFalse(
            RadarSurfacePolicy.evaluate(capability(RangingSource.BleChannelSounding)).showDirectionArrow,
        )
        // No source at all: nothing is offered, so nothing can point.
        assertFalse(RadarSurfacePolicy.evaluate(RangingCapability.NONE).showDirectionArrow)
        assertFalse(RadarSurfacePolicy.evaluate(RangingCapability.NONE).showRadarSurface)
        // UWB measures an angle: the live arrow is allowed.
        assertTrue(RadarSurfacePolicy.evaluate(capability(RangingSource.Uwb)).showDirectionArrow)

        // The pin arrow is never part of these four assertions: it asks the OS for the phone's own
        // position, not for a ranging session. PIN-1 v1.1 #9028.
        assertTrue(
            "the exemption must stay named in this test: $pinExemption",
            pinExemption.contains("#9028"),
        )
    }

    // MARK: - Source scanning

    /** `path:line:text` for every line of the main sources that reads the gate, comments excluded. */
    private fun consultSites(): List<Triple<String, Int, String>> {
        val root = sourceRoot()
        val sites = mutableListOf<Triple<String, Int, String>>()
        root.walkTopDown()
            .filter { it.isFile && it.name.endsWith(".kt") }
            .sortedBy { it.path }
            .forEach { file ->
                val relative = file.relativeTo(root).path.replace(File.separatorChar, '/')
                file.readLines().forEachIndexed { index, raw ->
                    val text = raw.trim()
                    if (text.startsWith("//") || text.startsWith("*") || text.startsWith("/*")) return@forEachIndexed
                    if (consultTokens.any { text.contains(it) }) {
                        sites += Triple(relative, index + 1, raw)
                    }
                }
            }
        return sites
    }

    /** The nearest `fun` declaration above [line] (1-based) in [relativePath]. */
    private fun enclosingFunction(relativePath: String, line: Int): String {
        val file = File(sourceRoot(), relativePath)
        val lines = file.readLines()
        val declaration = Regex("""\bfun\s+(\w+)\s*\(""")
        for (index in (line - 1) downTo 0) {
            val match = declaration.find(lines[index])
            if (match != null) return match.groupValues[1]
        }
        throw AssertionError("no enclosing function found above $relativePath:$line")
    }

    private fun sourceRoot(): File {
        val candidates = listOf(
            File("src/main/java"),
            File("app/src/main/java"),
        )
        return candidates.firstOrNull { it.isDirectory }
            ?: throw AssertionError(
                "main sources not found; looked in: " + candidates.joinToString { it.absolutePath },
            )
    }
}
