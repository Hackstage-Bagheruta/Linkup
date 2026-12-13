package org.linkup.app.uwbspike

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.BuildConfig
import org.linkup.app.debug.DeveloperTools
import java.io.File

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`), deliverable 3, debug half: the route **exists** here.
 *
 * This is the control for `UwbSpikeReleaseRouteAbsentTest` in `src/testRelease/`. Without it, that
 * test could be green because the class name is misspelled or because the whole feature was never
 * compiled — a guard that cannot fail is not a guard.
 */
class UwbSpikeDebugRoutePresentTest {

    @Test
    fun debugVariantIsDebug() {
        assertTrue("testDebugUnitTest must compile against the debug BuildConfig", BuildConfig.DEBUG)
    }

    @Test
    fun theSpikeScreenIsCompiledInTheDebugVariant() {
        val screen = Class.forName("org.linkup.app.uwbspike.UwbSpikeActivity")
        assertEquals("org.linkup.app.uwbspike.UwbSpikeActivity", screen.name)
        // The codec and the contract are the parts a release build must not even carry.
        assertEquals(
            "org.linkup.app.uwbspike.UwbSpikePayloadCodec",
            Class.forName("org.linkup.app.uwbspike.UwbSpikePayloadCodec").name,
        )
        assertEquals(
            "org.linkup.app.uwbspike.UwbSpikeContract",
            Class.forName("org.linkup.app.uwbspike.UwbSpikeContract").name,
        )
    }

    @Test
    fun theDeveloperToolsEntryPointIsLiveInDebug() {
        assertTrue("src/debug DeveloperTools is the real one", DeveloperTools.IS_AVAILABLE)
    }

    @Test
    fun theActivityIsDeclaredInTheDebugManifestOnly() {
        val module = moduleDir()
        val debugManifest = File(module, "src/debug/AndroidManifest.xml").readText()
        val mainManifest = File(module, "src/main/AndroidManifest.xml").readText()
        val releaseManifest = File(module, "src/release/AndroidManifest.xml")

        assertTrue(
            "the debug manifest must declare the spike activity",
            debugManifest.contains(".uwbspike.UwbSpikeActivity"),
        )
        assertFalse(
            "src/main must never mention the spike activity",
            mainManifest.contains("UwbSpike"),
        )
        assertFalse(
            "no release manifest may add the activity back",
            releaseManifest.exists() && releaseManifest.readText().contains("UwbSpike"),
        )
    }

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/AndroidManifest.xml").exists()) {
            dir = dir.parentFile
        }
        return dir
    }
}
