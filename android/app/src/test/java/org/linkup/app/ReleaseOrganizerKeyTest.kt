package org.linkup.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * AUDIT-1: the RFC 8032 demo organizer key must exist only in the debug source set.
 *
 * Release resources are read as plain files instead of through a resource loader so this test
 * also runs in a plain JVM unit test. It fails if the demo public key or seed leaks back into
 * `src/main`, which is exactly what ships in `assembleRelease`.
 */
class ReleaseOrganizerKeyTest {
    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    private val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        return dir
    }

    @Test
    fun releaseAssetsShipAnEmptyOrganizerKeyStore() {
        val mainKeys = File(moduleDir(), "src/main/assets/org_keys.json")
        assertTrue("main org_keys.json must exist", mainKeys.exists())
        val text = mainKeys.readText().trim()
        assertTrue("release key store must be empty, was: $text", text == "[]")
        assertFalse("release assets must not contain the demo pk", text.contains(demoPk, ignoreCase = true))
    }

    @Test
    fun debugAssetsKeepTheDemoOrganizerKey() {
        val debugKeys = File(moduleDir(), "src/debug/assets/org_keys.json")
        assertTrue("debug org_keys.json must exist", debugKeys.exists())
        val text = debugKeys.readText()
        assertTrue("debug assets must keep key_id 1", text.contains("\"key_id\": 1"))
        assertTrue("debug assets must keep the demo pk", text.contains(demoPk, ignoreCase = true))
    }

    @Test
    fun mainSourcesContainNoDemoOrganizerSeedOrPublicKey() {
        val mainRoot = File(moduleDir(), "src/main")
        val leaks = mainRoot.walkTopDown()
            .filter { it.isFile && it.extension in setOf("kt", "java", "json", "xml") }
            .filter { file ->
                val text = file.readText()
                text.contains(demoSeed, ignoreCase = true) || text.contains(demoPk, ignoreCase = true)
            }
            .map { it.relativeTo(moduleDir()).path }
            .toList()
        assertTrue("demo organizer key/seed leaked into src/main: $leaks", leaks.isEmpty())
    }
}
