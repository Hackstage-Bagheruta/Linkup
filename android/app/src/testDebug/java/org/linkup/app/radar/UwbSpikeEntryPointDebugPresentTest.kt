package org.linkup.app.radar

import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UWB-SPIKE-BRIDGE (task 70c69146): the debug entry point must exist in a debug build. The other half
 * of this pair - [UwbSpikeEntryPointReleaseAbsentTest] in `src/testRelease/` - proves it is gone from
 * release, which is what "Release builds must not contain the entry point" actually means.
 */
class UwbSpikeEntryPointDebugPresentTest {
    @Test
    fun debugBuildCarriesTheSpikeEntryPoint() {
        assertNotNull(
            "debug builds must ship the token screen",
            Class.forName("org.linkup.app.radar.UwbSpikeActivity"),
        )
        assertNotNull(
            "debug builds must ship the local-scope probe",
            Class.forName("org.linkup.app.radar.UwbSpikeLocalScope"),
        )
        assertTrue(org.linkup.app.debug.DeveloperTools.IS_AVAILABLE)
    }
}
