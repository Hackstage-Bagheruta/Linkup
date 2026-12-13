package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * LOC-FUSE §9 F2 ruling (task 7a3e58fc follow-up): **Android passes no heading accuracy into the
 * r6 plot, on purpose, and this file is what stops a future reader from "fixing" the null.**
 *
 * Why null is the honest value: Android's compass accuracy is a `SensorManager` *level*
 * (`SENSOR_STATUS_ACCURACY_{HIGH,MEDIUM,LOW,UNRELIABLE}` = 3..0), not an angle. §9 F2 compares
 * `headingAccuracyDeg` against [`Radar6.COMPASS_MAX_ACCURACY_DEG`] (45°), so feeding a level in
 * would be a fabricated number that silently passes the check (3.0 <= 45.0) while meaning
 * nothing. F2 also says unknown counts as usable, which is exactly a null here.
 *
 * So the contract has three parts, one test each:
 *  1. `nullHeadingAccuracyStillYieldsABearing` — null + everything else F2-true -> bearingKnown.
 *  2. `headingAccuracyIsDegreesAnd45IsTheCut` — the parameter's unit is degrees, so 90 hides the
 *     bearing while 0..45 keeps it (a sensor level would slip through — that is the trap).
 *  3. `noCallSiteFabricatesAHeadingAccuracy` — a source guard: nothing outside the model and its
 *     loc-fuse forwarder may even name `headingAccuracyDeg` in main sources.
 */
class Radar6HeadingAccuracyTest {

    // 60 m due north of the finder: well beyond 2 x halo, so F2 may grant a bearing.
    private val ownLat = 48.0
    private val ownLon = 11.0
    private val peerLat = 48.0 + 60.0 / 111_320.0
    private val peerLon = 11.0

    private fun plot(
        headingAccuracyDeg: Double?,
        now: Long = 1_000L,
        ownAccuracyM: Double = 5.0,
        peerAccuracyM: Double = 5.0,
    ): Radar6Plot.Point {
        val plot = Radar6.plotR6(
            now = now,
            own = Radar6.OwnFix(ownLat, ownLon, ownAccuracyM, age = 1L),
            peer = Radar6.PeerFix(peerLat, peerLon, peerAccuracyM, rxAt = now - 1L),
            headingAccuracyDeg = headingAccuracyDeg,
        )
        if (plot !is Radar6Plot.Point) {
            fail("a GPS fix on both sides must plot a point, got ${plot::class.simpleName}")
        }
        return plot as Radar6Plot.Point
    }

    @Test
    fun nullHeadingAccuracyStillYieldsABearing() {
        val p = plot(headingAccuracyDeg = null)
        // The rest of F2 holds: distance > 2 x halo (60 m vs ~14 m) and both accuracies <= 20 m.
        assertTrue("60 m must clear 2 x halo", p.trueDistanceM > 2.0 * p.haloM)
        assertTrue("F2: unknown heading accuracy counts as usable, so a bearing is known", p.bearingKnown)
        assertTrue("the bearing must be the true bearing, ~0 deg (due north)", p.bearingDeg < 5.0 || p.bearingDeg > 355.0)
        assertTrue("distance must stay the GPS distance, ${p.distanceM}", p.distanceM in 50.0..70.0)
    }

    @Test
    fun headingAccuracyIsDegreesAnd45IsTheCut() {
        assertEquals("F2's cut is 45 degrees", 45.0, Radar6.COMPASS_MAX_ACCURACY_DEG, 1e-9)
        assertTrue("0 deg accuracy keeps the bearing", plot(0.0).bearingKnown)
        assertTrue("45 deg accuracy still keeps the bearing", plot(45.0).bearingKnown)
        // A fabricated number in degrees is caught... and this is why a sensor LEVEL must never be
        // passed: 3.0 would pass the check while meaning "high", not "3 degrees".
        assertTrue("3.0 is inside the degree window, which is precisely the trap", plot(3.0).bearingKnown)
        assertEquals(
            "90 deg accuracy must hide the bearing (F2: direction only when it can be known)",
            false,
            plot(90.0).bearingKnown,
        )
        assertEquals("NaN is not a usable accuracy", false, plot(Double.NaN).bearingKnown)
        assertEquals("a negative accuracy is not a usable one", false, plot(-1.0).bearingKnown)
    }

    @Test
    fun noCallSiteFabricatesAHeadingAccuracy() {
        // Rule: in main sources every `headingAccuracyDeg =` must be either the parameter's own
        // declaration/null default, or a verbatim pass-through. A comment may talk about the
        // decision freely (no `=`), but no line may hand it a number — that is the fabrication.
        // Not `==` (the compassOk comparison and any null test are fine; only an assignment counts).
        val assign = Regex("""(?<![=!<>])headingAccuracyDeg\s*=(?!=)\s*(.+)$""")
        val offenders = mutableListOf<String>()
        val hits = mutableListOf<String>()
        var seen = 0
        for (file in mainSources()) {
            file.readText(Charsets.UTF_8).lineSequence().forEachIndexed { i, line ->
                val m = assign.find(line.substringBefore("//")) ?: return@forEachIndexed
                val rhs = m.groupValues[1].trim().trimEnd(',').trim()
                seen++
                hits += "${file.name}:${i + 1} `headingAccuracyDeg = $rhs`"
                if (rhs != "headingAccuracyDeg" && rhs != "null") {
                    offenders += "${file.name}:${i + 1} `headingAccuracyDeg = $rhs`"
                }
            }
        }
        // A guard that sees nothing is a guard that lies: the loc-fuse forward to Radar6.plotR6
        // must always be among the hits (its own `: Double? = null` declaration is not an
        // assignment line, so the forward is the one hit that has to exist today).
        assertTrue(
            "the guard must have seen the loc-fuse pass-through to Radar6.plotR6, saw $seen hit(s): $hits",
            hits.any { it.startsWith("LocFuse.kt") && it.endsWith("headingAccuracyDeg`") },
        )
        if (offenders.isNotEmpty()) {
            fail(
                "LOC-FUSE §9 F2: do not wire a heading accuracy from SensorManager. Android's " +
                    "compass accuracy is a 0..3 LEVEL, not degrees, and null (unknown) already " +
                    "counts as usable, so a level would pass the 45-degree check while meaning " +
                    "nothing. Offenders: $offenders",
            )
        }
    }

    // --- source walking (same shape as DesignTokenSourceGuardTest / ReleaseOrganizerKeyTest) ---

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile!!
        }
        return dir
    }

    private fun mainSources(): List<File> {
        val root = File(moduleDir(), "src/main/java/org/linkup/app")
        assertTrue("main sources must exist at $root", root.isDirectory)
        return root.walkTopDown().filter { it.isFile && it.extension == "kt" }.toList()
    }
}
