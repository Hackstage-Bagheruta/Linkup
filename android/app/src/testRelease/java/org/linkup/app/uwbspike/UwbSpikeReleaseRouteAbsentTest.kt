package org.linkup.app.uwbspike

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.BuildConfig
import org.linkup.app.debug.DeveloperTools
import java.io.File

/**
 * UWB-SPIKE-ANDROID (task `e05cecdc`), deliverable 3, release half: **release has no route to the
 * debug UWB screen.**
 *
 * This suite runs only as `:app:testReleaseUnitTest`, i.e. compiled against the release variant, so
 * `src/debug/` is not on its classpath and `src/release/DeveloperTools.kt` is the stub:
 *
 * 1. the screen, the codec and the contract are not merely unreachable — they do not exist;
 * 2. the release `DeveloperTools` says `IS_AVAILABLE = false` and its `openUwbSpikeScreen` is a no-op;
 * 3. no source set that ships in the release APK mentions the spike.
 */
class UwbSpikeReleaseRouteAbsentTest {

    @Test
    fun releaseVariantIsNotDebug() {
        assertFalse("testReleaseUnitTest must compile against the release BuildConfig", BuildConfig.DEBUG)
    }

    @Test
    fun theSpikeScreenDoesNotExistInRelease() {
        for (name in listOf(
            "org.linkup.app.uwbspike.UwbSpikeActivity",
            "org.linkup.app.uwbspike.UwbSpikePayloadCodec",
            "org.linkup.app.uwbspike.UwbSpikeContract",
            "org.linkup.app.uwbspike.UwbSpikeRanging",
            "org.linkup.app.uwbspike.UwbSpikeSessionPlan",
        )) {
            val loaded = try {
                Class.forName(name)
            } catch (_: ClassNotFoundException) {
                null
            }
            assertEquals("$name must not be compiled into a release build", null, loaded)
        }
    }

    @Test
    fun theDeveloperToolsStubOffersNoRouteInRelease() {
        assertFalse(
            "the release stub must report itself unavailable, which hides the Developer section",
            DeveloperTools.IS_AVAILABLE,
        )
        // The no-op signature is exercised so a future refactor cannot leave a live call here.
        DeveloperTools.openUwbSpikeScreen(null)
        // A release build's debug formatters are stubs too; nothing here can reveal a peer identity.
        assertEquals(null, DeveloperTools.formatDebugOwnId(org.linkup.app.protocol.Bytes8.fromHex("0123456789abcdef")))
    }

    @Test
    fun noShippingSourceSetMentionsTheSpike() {
        val module = moduleDir()
        // Only source sets that are compiled into a release APK: test source sets are not shipped.
        for (sourceSet in listOf("src/main", "src/release")) {
            val root = File(module, sourceSet)
            if (!root.exists()) continue
            root.walkTopDown()
                .filter { it.isFile && it.extension in setOf("kt", "xml", "java") }
                .forEach { file ->
                    val text = file.readText()
                    assertFalse(
                        "${file.relativeTo(module)} ships in the release APK and must not mention the UWB spike",
                        text.contains("uwbspike") || text.contains("UwbSpikeActivity"),
                    )
                }
        }
    }

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/AndroidManifest.xml").exists()) {
            dir = dir.parentFile
        }
        return dir
    }
}
