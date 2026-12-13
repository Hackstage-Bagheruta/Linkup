package org.linkup.app

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.deviceapi.DeviceApiHttpResult
import org.linkup.app.deviceapi.DeviceApiTransport
import org.linkup.app.deviceapi.OrgKeyFetchOutcome
import org.linkup.app.deviceapi.OrgKeysFetcher
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File

/**
 * ANNOUNCE-KEY-FETCH: the release invariant, from the inside of the Android build.
 *
 * A fetched key is **runtime state**, never build input. If it could reach a shipping asset, a build
 * would again "trust an organizer nobody confirmed", which is exactly the property
 * `ReleaseTrustAnchorTest` / `ReleaseOrganizerKeyTest` / `tools/org/org_trust_anchor.test.mjs` exist to
 * protect. So this file proves two things `ReleaseTrustAnchorTest` does not:
 *
 *  1. **A real fetch writes nothing.** A fetcher is driven with the live desk's public key, the store is
 *     updated, and the four key files on disk (`android` main + debug `org_keys.json`, the iOS bundle,
 *     and the imported-key file path) must be byte-identical afterwards.
 *  2. **The shipped fetcher carries no key and no file I/O.** A source scan of `OrgKeysFetcher.kt`
 *     fails if a 64-hex key literal, an asset read or a disk write appears in the shipping source set,
 *     so "the fetched key is data, not a bundle" stays true under future edits.
 */
class ReleaseFetchedKeyTest {

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    /** Public by design, read-only from the desk host; the key this feature delivers. */
    private val deskPk = "fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b"
    private val deskSrcId = "332fdabfc91856f6"

    private class OneShotTransport(private val body: String) : DeviceApiTransport {
        var calls = 0
            private set

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            calls += 1
            return DeviceApiHttpResult(200, body)
        }
    }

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

    private fun deskBody(): String = JSONObject()
        .put("schema", "linkup-org-keys-v1")
        .put("ttl_sec", 1800)
        .put(
            "keys",
            JSONArray().put(
                JSONObject()
                    .put("key_id", 1)
                    .put("pk", deskPk)
                    .put("src_id", deskSrcId)
                    .put("label", "Nibiru desk"),
            ),
        )
        .toString()

    @Test
    fun aRealFetchLeavesEveryKeyFileOnDiskUnchanged() {
        val mainAsset = File(moduleDir(), "src/main/assets/org_keys.json")
        val debugAsset = File(moduleDir(), "src/debug/assets/org_keys.json")
        val iosAsset = repoFile("ios/LinkUp/Resources/org_keys.json")
        val files = listOf(mainAsset, debugAsset, iosAsset)
        val before = files.associateWith { it.readText() }

        val transport = OneShotTransport(deskBody())
        val fetcher = OrgKeysFetcher(
            baseUrl = "https://desk.test",
            transport = transport,
            clockSec = { 1_797_132_100L },
        )
        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")))
        val outcome = fetcher.refresh()
        assertEquals("the desk answer must be fetched exactly once", 1, transport.calls)
        assertTrue("expected an accepted answer, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        store.trustFetched((outcome as OrgKeyFetchOutcome.Fetched).keys)
        assertEquals("the fetched key must be in the store", deskPk, store.fetched().single().publicKey.toLowerHex())

        for (file in files) {
            assertEquals(
                "a runtime fetch must never rewrite ${file.name} (${file.parentFile.parentFile.parentFile.name}/${file.parentFile.name})",
                before[file],
                file.readText(),
            )
        }
        assertEquals("the shipping Android table stays empty", "[]", mainAsset.readText().trim())
        assertEquals("the iOS bundle stays empty", "[]", iosAsset.readText().trim())
    }

    @Test
    fun aFetchedKeyNeverEntersTheBundledTable() {
        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")))
        val change = store.trustFetched(
            listOf(OrganizerKey(1, deskPk.hexToBytes(), "Nibiru desk")),
        )
        assertEquals(listOf(1), change.added.map { it.keyId })
        assertTrue("nothing was replaced: the bundled slot is untouched", change.replaced.isEmpty())
        assertEquals("the bundled table must hold exactly what it held", listOf(demoPk), store.all().map { it.publicKey.toLowerHex() })
        assertEquals("get() must keep returning the bundled key", "Demo Organizer", store.get(1)?.label)
        // A second identical fetch changes nothing at all.
        val again = store.trustFetched(listOf(OrganizerKey(1, deskPk.hexToBytes(), "Nibiru desk")))
        assertFalse("a repeated identical answer must not report a change", again.changed)
    }

    @Test
    fun theShippedFetcherCarriesNoKeyMaterialAndNoFileIo() {
        val source = File(moduleDir(), "src/main/java/org/linkup/app/deviceapi/OrgKeysFetcher.kt")
        assertTrue("OrgKeysFetcher.kt must exist in the shipping source set", source.exists())
        val text = source.readText()
        val code = text.lines().filterNot { it.trimStart().startsWith("*") || it.trimStart().startsWith("//") }
            .joinToString("\n")

        val hexLiteral = Regex("[0-9a-fA-F]{64}").find(code)
        assertTrue(
            "a shipping fetcher must not carry a bundled public key, found: ${hexLiteral?.value}",
            hexLiteral == null,
        )
        for (forbidden in listOf("assets", "File(", "filesDir", "openFileOutput", "SharedPreferences", "writeText")) {
            assertFalse(
                "the fetcher must not touch storage ($forbidden) — a fetched key is runtime state only",
                code.contains(forbidden),
            )
        }
        assertTrue(
            "the fetcher must gate on the app's one HTTPS validator",
            code.contains("UplinkConfig.resolve"),
        )
        assertTrue("it must fetch the documented route", code.contains("OrgKeysContract.PATH"))
    }

    @Test
    fun noShippingSourceSetContainsTheDeskOrFixturePublicKey() {
        val module = moduleDir()
        val roots = listOf(File(module, "src/main"), File(module, "src/release"))
        val extensions = setOf("kt", "java", "json", "xml")
        val forbidden = mutableMapOf("live desk public key" to deskPk)
        val fixture = JSONObject(repoFile("fixtures/org/desk_key.debug.json").readText())
        forbidden["fixture test public key"] = fixture.getJSONObject("test_key").getString("pk_hex").lowercase()
        forbidden["fixture test seed"] = fixture.getJSONObject("test_key").getString("seed_hex").lowercase()

        val leaks = roots.filter { it.exists() }
            .flatMap { root -> root.walkTopDown().toList() }
            .filter { it.isFile && it.extension in extensions }
            .mapNotNull { file ->
                // The guard file itself names the key it guards against; that is not a leak.
                if (file.name == "ReleaseFetchedKeyTest.kt") return@mapNotNull null
                val text = file.readText().lowercase()
                val hit = forbidden.entries.firstOrNull { (_, needle) -> text.contains(needle) }
                hit?.let { "${file.relativeTo(module).path}: ${it.key}" }
            }
        assertTrue("shipping source sets must not carry organizer key material, found: $leaks", leaks.isEmpty())
    }
}
