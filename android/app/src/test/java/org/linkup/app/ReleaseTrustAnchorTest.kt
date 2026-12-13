package org.linkup.app

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * ANNOUNCE-KEY: the release invariant that makes the demo safe.
 *
 * A shipped build must trust NO organizer key (SPEC §7.2 + AUDIT-1): the attendee either trains a
 * phone by hand or confirms a scanned key. Everything that makes a DEVICE work — the RFC 8032 demo
 * key and the desk trust anchor generated from `fixtures/org/desk_key.debug.json` — lives in a debug
 * source set only.
 *
 * This test fails the build the moment a key lands in a shipping source set, or the generated debug
 * artifacts stop matching the fixture that names where the key came from.
 */
class ReleaseTrustAnchorTest {

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    private val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"

    private fun moduleDir(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, "src/main/assets/org_keys.json").exists()) {
            dir = dir.parentFile
        }
        return dir
    }

    private fun repoFile(relative: String): File {
        var dir = moduleDir()
        while (dir.parentFile != null && !File(dir, relative).exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, relative)
        assertTrue("expected $relative in the worktree", file.exists())
        return file
    }

    private fun keyFixture(): JSONObject = JSONObject(repoFile("fixtures/org/desk_key.debug.json").readText())

    private fun shippingFiles(): List<File> {
        val module = moduleDir()
        val roots = listOf(File(module, "src/main"), File(module, "src/release"))
        val extensions = setOf("kt", "java", "json", "xml")
        return roots.filter { it.exists() }
            .flatMap { root -> root.walkTopDown().toList() }
            .filter { it.isFile && it.extension in extensions }
    }

    @Test
    fun releaseShipsAnEmptyOrganizerTrustStore() {
        val android = File(moduleDir(), "src/main/assets/org_keys.json")
        assertTrue("src/main/assets/org_keys.json must exist", android.exists())
        assertEquals("a release build must ship an empty organizer table", "[]", android.readText().trim())

        val ios = repoFile("ios/LinkUp/Resources/org_keys.json")
        assertEquals("the iOS bundle must ship an empty organizer table", "[]", ios.readText().trim())
    }

    @Test
    fun noDebugKeyMaterialReachesAShippingSourceSet() {
        val forbidden = mutableMapOf(
            "demo public key" to demoPk,
            "demo seed" to demoSeed,
        )
        val testKey = keyFixture().getJSONObject("test_key")
        forbidden["fixture test public key"] = testKey.getString("pk_hex")
        forbidden["fixture test seed"] = testKey.getString("seed_hex")
        val deskPk = keyFixture().getJSONObject("desk").optString("pk_hex", "")
        if (deskPk.isNotEmpty() && deskPk != "null") forbidden["desk public key"] = deskPk.lowercase()

        val leaks = shippingFiles().mapNotNull { file ->
            val text = file.readText().lowercase()
            val hit = forbidden.entries.firstOrNull { (_, needle) -> text.contains(needle.lowercase()) }
            hit?.let { "${file.relativeTo(moduleDir()).path}: ${it.key}" }
        }
        assertTrue("shipping source sets must not carry organizer key material, found: $leaks", leaks.isEmpty())
    }

    @Test
    fun debugAssetHoldsTheDemoKeyPlusExactlyWhatTheFixtureNames() {
        val entries = JSONArray(File(moduleDir(), "src/debug/assets/org_keys.json").readText())
        assertTrue("the demo key must stay bundled at key_id 1", entries.length() >= 1)
        val first = entries.getJSONObject(0)
        assertEquals(1, first.getInt("key_id"))
        assertEquals(demoPk, first.getString("pk"))

        val desk = keyFixture().getJSONObject("desk")
        val deskPk = desk.optString("pk_hex", "")
        val deskConfigured = deskPk.isNotEmpty() && deskPk != "null"

        val byId = (0 until entries.length()).associate { i ->
            val obj = entries.getJSONObject(i)
            obj.getInt("key_id") to obj.getString("pk")
        }
        if (deskConfigured) {
            assertEquals(
                "the debug asset must carry the desk key the fixture names",
                deskPk.lowercase(),
                byId[desk.getInt("key_id")],
            )
        } else {
            assertEquals("with an empty desk slot the debug asset holds only the demo key", 1, entries.length())
        }

        val testPk = keyFixture().getJSONObject("test_key").getString("pk_hex")
        assertFalse("the repo-known test key must never be bundled into a build", byId.containsValue(testPk))
        for ((keyId, pk) in byId) {
            assertTrue("key_id $keyId out of the §7.2 range 1..8", keyId in 1..8)
            assertEquals("pk must be 64 lowercase hex", 64, pk.length)
            assertEquals(pk.lowercase(), pk)
        }
    }

    @Test
    fun iosDebugAnchorSourceIsGeneratedAndGuardedByDebug() {
        val generated = repoFile("ios/LinkUp/Protocol/DeskTrustAnchor.generated.swift")
        val text = generated.readText()
        assertTrue("the generated iOS anchor must announce itself as generated",
            text.startsWith("// GENERATED FILE"))
        assertTrue("the iOS anchor must be compiled only in DEBUG builds", text.contains("#if DEBUG"))
        assertTrue(text.contains("#endif"))

        val desk = keyFixture().getJSONObject("desk")
        val deskPk = desk.optString("pk_hex", "")
        val expected = if (deskPk.isNotEmpty() && deskPk != "null") deskPk.lowercase() else null
        val literals = Regex("publicKeyHex: \"([0-9a-f]{64})\"").findAll(text).map { it.groupValues[1] }.toList()
        if (expected == null) {
            assertTrue("with an empty desk slot the iOS anchor must compile an empty table, got $literals",
                literals.isEmpty())
        } else {
            assertEquals("the iOS anchor must carry exactly the fixture's desk key", listOf(expected), literals)
        }

        assertFalse("a key file must never live in the shipped iOS Resources directory",
            generated.absolutePath.replace('\\', '/').contains("/ios/LinkUp/Resources/"))
    }
}
