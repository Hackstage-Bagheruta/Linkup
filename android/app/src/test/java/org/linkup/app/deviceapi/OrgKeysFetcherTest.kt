package org.linkup.app.deviceapi

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameDecodeResult
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.BroadcastVerifyResult
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File

/**
 * ANNOUNCE-KEY-FETCH: the four trust rules from `OrgKeysFetcher`'s docblock, asserted against the real
 * class through a fake transport (no socket, no Android).
 *
 * The keys and frames used here are the repository's own fixtures, not invented ones:
 *  - `fixtures/org/desk_key.debug.json#test_key` — the key `sample_frame` is actually signed with;
 *  - `fixtures/org/desk_frame.debug.json#sample_frame` — a real 183 B organizer BCAST;
 *  - the live desk's public half (`key_id 1`, `pk fc7eba49…`, `src_id 332fdabfc91856f6`) from
 *    `docs/ops/ANNOUNCE-KEY-TRUST.md`, which is the key this feature exists to deliver.
 */
class OrgKeysFetcherTest {

    private class FakeTransport(private val answers: MutableList<DeviceApiHttpResult>) : DeviceApiTransport {
        val requests = ArrayList<Request>()

        data class Request(val method: String, val url: String, val bearer: String?, val jsonBody: String?)

        override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult {
            requests.add(Request(method, url, bearer, jsonBody))
            return if (answers.isEmpty()) DeviceApiHttpResult(0, "") else answers.removeAt(0)
        }
    }

    private val demoPk = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    /** Public by design: docs/ops/ANNOUNCE-KEY-TRUST.md §1 (seed never leaves the desk host). */
    private val deskPk = "fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b"
    private val deskSrcId = "332fdabfc91856f6"
    private val now = 1_797_132_000L

    private fun repoFile(relative: String): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir.parentFile != null && !File(dir, relative).exists()) {
            dir = dir.parentFile
        }
        val file = File(dir, relative)
        assertTrue("expected $relative in the worktree", file.exists())
        return file
    }

    private fun testKey(): OrganizerKey {
        val t = JSONObject(repoFile("fixtures/org/desk_key.debug.json").readText()).getJSONObject("test_key")
        return OrganizerKey(t.getInt("key_id"), t.getString("pk_hex").hexToBytes(), t.getString("label"))
    }

    /** The exact bytes of the live desk's own signed announcement, from the checked-in fixture. */
    private fun sampleFrameHex(): String =
        JSONObject(repoFile("fixtures/org/desk_frame.debug.json").readText())
            .getJSONObject("sample_frame")
            .getString("hex")

    private fun deskBody(vararg keys: JSONObject, ttlSec: Long? = 1800): String {
        val arr = JSONArray()
        keys.forEach { arr.put(it) }
        val envelope = JSONObject().put("schema", OrgKeysContract.SCHEMA).put("keys", arr)
        if (ttlSec != null) envelope.put("ttl_sec", ttlSec)
        return envelope.toString()
    }

    private fun keyEntry(keyId: Int, pk: String, srcId: String? = null, label: String = "Desk"): JSONObject {
        val obj = JSONObject().put("key_id", keyId).put("pk", pk).put("label", label)
        if (srcId != null) obj.put("src_id", srcId)
        return obj
    }

    private fun fetcher(
        transport: DeviceApiTransport,
        baseUrl: String = "https://desk.test",
    ) = OrgKeysFetcher(baseUrl = baseUrl, transport = transport, clockSec = { now })

    // --- rule 1: HTTPS only, no fallback ---------------------------------------------------------

    @Test
    fun aPlaintextOriginNeverOpensASocket() {
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk)))))
        val outcome = fetcher(transport, baseUrl = "http://desk.test").refresh()
        assertEquals(OrgKeyFetchOutcome.NotConfigured, outcome)
        assertTrue("a plaintext build must not even try, saw ${transport.requests}", transport.requests.isEmpty())
    }

    @Test
    fun anOriginWithAPathOrNoHostNeverFetches() {
        for (bad in listOf("", "  ", "https://desk.test/org", "https://user@desk.test", "ftp://desk.test")) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk)))))
            val outcome = fetcher(transport, baseUrl = bad).refresh()
            assertEquals("baseUrl='$bad'", OrgKeyFetchOutcome.NotConfigured, outcome)
            assertTrue("baseUrl='$bad' opened a socket", transport.requests.isEmpty())
        }
    }

    @Test
    fun theRequestIsAPlainGetToTheDocumentedRouteWithNoIdentity() {
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk)))))
        fetcher(transport).refresh()
        assertEquals(1, transport.requests.size)
        val req = transport.requests.single()
        assertEquals("GET", req.method)
        assertEquals("https://desk.test/org/v1/keys", req.url)
        assertNull("fetching a public key must not carry the install identity", req.bearer)
        assertNull("a GET carries no body", req.jsonBody)
    }

    // --- happy path + rule 2: TTL governs refetching only ---------------------------------------

    @Test
    fun theLiveDeskKeyIsAcceptedAndCached() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId, "Nibiru desk")))),
        )
        val outcome = fetcher(transport).refresh()
        assertTrue("expected an accepted response, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        outcome as OrgKeyFetchOutcome.Fetched
        assertEquals(listOf(1), outcome.keys.map { it.keyId })
        assertEquals(deskPk, outcome.keys.single().publicKey.toLowerHex())
        assertEquals("added must name the new key_id", listOf(1), outcome.added.map { it.keyId })
        assertTrue("a first fetch replaces nothing", outcome.replaced.isEmpty())
        assertEquals(1800L, outcome.ttlSec)
        assertEquals(now + 1800L, outcome.expiresAtSec)
    }

    @Test
    fun insideTheTtlNoSecondRequestIsMade() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId)))),
        )
        val f = fetcher(transport)
        assertTrue(f.refresh() is OrgKeyFetchOutcome.Fetched)
        val second = f.refresh(nowSec = now + 60)
        assertTrue("expected a cache hit, got $second", second is OrgKeyFetchOutcome.Cached)
        assertEquals(1, transport.requests.size)
        assertEquals(now + 1800L, (second as OrgKeyFetchOutcome.Cached).expiresAtSec)
        assertTrue(f.isFresh(now + 60))
    }

    @Test
    fun pastTheTtlExactlyOneMoreRequestIsMade() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId), ttlSec = 60)),
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId), ttlSec = 60)),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        assertFalse(f.isFresh(now + 60))
        f.refresh(nowSec = now + 61)
        assertEquals(2, transport.requests.size)
    }

    @Test
    fun forceRefetchesInsideTheWindow() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        assertTrue(f.refresh(nowSec = now + 1, force = true) is OrgKeyFetchOutcome.Fetched)
        assertEquals(2, transport.requests.size)
    }

    // --- rule 3: a failure never widens trust ---------------------------------------------------

    @Test
    fun aServerErrorKeepsThePreviouslyTrustedKey() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(500, "{\"error\":\"boom\"}"),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val failed = f.refresh(nowSec = now + 5000)
        assertTrue("expected a failure, got $failed", failed is OrgKeyFetchOutcome.Failed)
        assertEquals("status_500", (failed as OrgKeyFetchOutcome.Failed).reason)
        assertEquals("the cached key must survive a failed refresh", listOf(1), f.cachedKeys().map { it.keyId })
        assertEquals(listOf(1), failed.keptKeys.map { it.keyId })
    }

    @Test
    fun aDeadNetworkKeepsTrustAndIsCalledOffline() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(0, ""),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val failed = f.refresh(nowSec = now + 5000) as OrgKeyFetchOutcome.Failed
        assertEquals("offline", failed.reason)
        assertEquals(1, f.cachedKeys().size)
    }

    @Test
    fun a404KeepsTrustUnchanged() {
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(404, "{\"error\":\"not_found\"}")))
        val f = fetcher(transport)
        val failed = f.refresh()
        assertEquals("status_404", (failed as OrgKeyFetchOutcome.Failed).reason)
        assertTrue("nothing may be trusted from a 404", f.cachedKeys().isEmpty())
        assertNull(f.cacheExpiresAtSec())
    }

    @Test
    fun anUnparsableBodyTrustsNothing() {
        for (body in listOf("", "   ", "<html>", "[{", "{}", "{\"keys\":\"nope\"}", "{\"schema\":\"other\",\"keys\":[]}")) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, body)))
            val f = fetcher(transport)
            val failed = f.refresh()
            assertTrue("body='$body' must not be accepted, got $failed", failed is OrgKeyFetchOutcome.Failed)
            assertTrue("body='$body' trusted something", f.cachedKeys().isEmpty())
        }
    }

    @Test
    fun oneBadEntryRejectsTheWholeResponse() {
        // A desk that publishes two keys, the second one with a 63-hex pk. Accepting the good half would
        // be "the answer was partly believable", which is not a trust rule anyone can reason about.
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(
                    200,
                    deskBody(keyEntry(1, deskPk, deskSrcId), keyEntry(2, deskPk.dropLast(1))),
                ),
            ),
        )
        val f = fetcher(transport)
        val failed = f.refresh()
        assertEquals("invalid_pk_hex", (failed as OrgKeyFetchOutcome.Failed).reason)
        assertTrue("a partly valid response must install nothing", f.cachedKeys().isEmpty())
    }

    @Test
    fun aSrcIdThatDoesNotMatchThePublicKeyIsRejected() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, "0123456789abcdef")))),
        )
        val f = fetcher(transport)
        assertEquals("invalid_src_id", (f.refresh() as OrgKeyFetchOutcome.Failed).reason)
        assertTrue(f.cachedKeys().isEmpty())
    }

    @Test
    fun keyIdsOutsideTheSpecRangeAreRejected() {
        for (id in listOf(0, 9, 255, -1)) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(id, deskPk)))))
            val f = fetcher(transport)
            val failed = f.refresh()
            assertEquals("key_id=$id", "invalid_key_id", (failed as OrgKeyFetchOutcome.Failed).reason)
        }
    }

    @Test
    fun aDuplicateKeyIdOrTooManyKeysIsRejected() {
        val dup = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk), keyEntry(1, demoPk))),
            ),
        )
        assertEquals("invalid_duplicate_key_id", (fetcher(dup).refresh() as OrgKeyFetchOutcome.Failed).reason)

        val arr = JSONArray()
        for (i in 1..9) arr.put(keyEntry(i, deskPk))
        val many = FakeTransport(mutableListOf(DeviceApiHttpResult(200, JSONObject().put("keys", arr).toString())))
        assertEquals("invalid_too_many_keys", (fetcher(many).refresh() as OrgKeyFetchOutcome.Failed).reason)
    }

    @Test
    fun anAbsurdTtlIsRejected() {
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk), ttlSec = 999_999))))
        assertEquals("invalid_ttl_sec", (fetcher(transport).refresh() as OrgKeyFetchOutcome.Failed).reason)
    }

    @Test
    fun aTransportThatThrowsIsOneVerdictNotACrash() {
        val transport = object : DeviceApiTransport {
            override fun send(method: String, url: String, bearer: String?, jsonBody: String?): DeviceApiHttpResult =
                throw IllegalStateException("TLS handshake failed")
        }
        val f = fetcher(transport)
        val failed = f.refresh()
        assertEquals("offline", (failed as OrgKeyFetchOutcome.Failed).reason)
        assertTrue(f.cachedKeys().isEmpty())
    }

    // --- the shapes the desk may legitimately serve --------------------------------------------

    @Test
    fun aBareArrayBodyIsAccepted() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, JSONArray().put(keyEntry(1, deskPk, deskSrcId)).toString())),
        )
        val outcome = fetcher(transport).refresh()
        assertTrue("a bare array must parse, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        assertEquals(OrgKeysContract.DEFAULT_TTL_SEC, (outcome as OrgKeyFetchOutcome.Fetched).ttlSec)
    }

    @Test
    fun anUppercasePkIsNormalisedNotRejected() {
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk.uppercase())))))
        val outcome = fetcher(transport).refresh() as OrgKeyFetchOutcome.Fetched
        assertEquals(deskPk, outcome.keys.single().publicKey.toLowerHex())
    }

    @Test
    fun anEmptyKeyListIsAuthoritativeAndNarrowsTrust() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(200, deskBody()),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val outcome = f.refresh(nowSec = now + 5000) as OrgKeyFetchOutcome.Fetched
        assertTrue("an empty authoritative answer narrows the fetched set", outcome.keys.isEmpty())
        assertTrue(f.cachedKeys().isEmpty())
    }

    @Test
    fun aRotationReplacesOnlyThePreviouslyFetchedKey() {
        val otherPk = Ed25519Crypto.publicKeyFromSeed(testKey().publicKey.copyOf()).toLowerHex()
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(2, deskPk, deskSrcId))),
                DeviceApiHttpResult(200, deskBody(keyEntry(2, otherPk))),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val rotated = f.refresh(nowSec = now + 5000) as OrgKeyFetchOutcome.Fetched
        assertEquals(listOf(2), rotated.replaced.map { it.keyId })
        assertTrue("a rotation adds nothing", rotated.added.isEmpty())
        assertEquals(otherPk, rotated.keys.single().publicKey.toLowerHex())
    }

    // --- rule 2 + 4 together: the fetched key is what makes a real frame verify ------------------

    @Test
    fun aFetchedKeyVerifiesTheRealSignedFrameAndSurvivesTtlAndAFailedRefresh() {
        val key = testKey()
        val transport = FakeTransport(
            mutableListOf(
                // The fixture's own key, served the way the desk would serve it (key_id 7, with src_id).
                DeviceApiHttpResult(
                    200,
                    deskBody(keyEntry(key.keyId, key.publicKey.toLowerHex(), key.expectedSrcId.toHex()), ttlSec = 60),
                ),
                DeviceApiHttpResult(0, ""),
            ),
        )
        val f = fetcher(transport)
        val store = OrgKeyStore()
        val fetched = f.refresh() as OrgKeyFetchOutcome.Fetched
        store.trustFetched(fetched.keys)

        val frame = (FrameCodec.decode(sampleFrameHex().hexToBytes()) as FrameDecodeResult.Ok).frame
        val before = store.verifyBroadcast(frame)
        assertTrue("a fetched key must verify the real signed frame, got $before", before is BroadcastVerifyResult.Valid)
        assertEquals(key.keyId, (before as BroadcastVerifyResult.Valid).key.keyId)

        // TTL elapsed AND the refresh failed: the key is still cached, so the frame still verifies.
        val failed = f.refresh(nowSec = now + 999) as OrgKeyFetchOutcome.Failed
        assertFalse(f.isFresh(now + 999))
        assertEquals(1, failed.keptKeys.size)
        assertEquals(1, f.cachedKeys().size)
        val after = store.verifyBroadcast(frame)
        assertTrue("a cached key must keep verifying past its TTL, got $after", after is BroadcastVerifyResult.Valid)
    }

    @Test
    fun aFetchedKeyNeverRevokesTheBundledKeyAtTheSameSlot() {
        // The live desk signs with key_id 1, which is also the bundled demo slot: the fetch must let both
        // verify (src_id tells them apart) instead of silently overwriting the attendee's own key.
        val demoKey = OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")
        val store = OrgKeyStore(listOf(demoKey))
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId)))))
        val f = fetcher(transport)
        store.trustFetched((f.refresh() as OrgKeyFetchOutcome.Fetched).keys)

        assertEquals("the bundled table must be untouched", listOf(demoKey), store.all())
        assertEquals("the fetched key lives in its own slot", listOf(1), store.fetched().map { it.keyId })
        assertEquals(deskPk, store.fetched().single().publicKey.toLowerHex())
        // The src_id of the live desk's key is the one recorded in the fixture; the demo key's is not.
        assertEquals(deskSrcId, Ed25519Crypto.orgSrcId(deskPk.hexToBytes()).toHex())
        assertFalse(Ed25519Crypto.orgSrcId(demoPk.hexToBytes()).toHex() == deskSrcId)
    }
}

/** Local mirror of the store's hex helper so the assertions read the same as the production code. */
private fun ByteArray.toHex(): String = toLowerHex()
