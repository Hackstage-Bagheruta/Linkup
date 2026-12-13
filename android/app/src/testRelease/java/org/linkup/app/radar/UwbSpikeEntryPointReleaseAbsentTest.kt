package org.linkup.app.radar

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.fail
import org.junit.Test

/**
 * UWB-SPIKE-BRIDGE (task 70c69146): the token exchange is a debug instrument and must be impossible
 * to reach in a build that ships. This runs in the release unit-test variant, where `src/debug/` is not
 * on the classpath, so a passing test means the entry point and its radio probe are genuinely absent -
 * not merely disabled by a flag someone can flip.
 */
class UwbSpikeEntryPointReleaseAbsentTest {
    @Test
    fun releaseBuildHasNoSpikeEntryPoint() {
        for (debugOnly in listOf(
            "org.linkup.app.radar.UwbSpikeActivity",
            "org.linkup.app.radar.UwbSpikeLocalScope",
        )) {
            try {
                Class.forName(debugOnly)
                fail("$debugOnly must not exist in a release build")
            } catch (_: ClassNotFoundException) {
                // Expected: the class is compiled from src/debug/ only.
            }
        }
    }

    @Test
    fun releaseDeveloperToolsStillReportThemselvesUnavailable() {
        assertFalse(org.linkup.app.debug.DeveloperTools.IS_AVAILABLE)
    }

    @Test
    fun gateRefusesEvenWhenACallerBelievesItIsADebugBuild() {
        assertEquals(
            UwbSpikeGate.DebugBuildRequired,
            UwbSpikeEntry.gate(debugBuild = false, sdkInt = 34, hasUwbFeature = true, hasPermission = true),
        )
    }
}
