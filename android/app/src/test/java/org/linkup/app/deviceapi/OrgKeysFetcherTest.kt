package org.linkup.app.deviceapi

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BroadcastVerifyResult
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameDecodeResult
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.io.File

/**
 * ANNOUNCE-KEY-FETCH: the trust rules from `OrgKeysFetcher`'s docblock, asserted against the real
 * class through a fake transport (no socket, no Android). The rules and their refusals are aligned with
 * the iOS half (`ios/LinkUp/Models/OrganizerKeyFetch.swift`, R1-R7) so both platforms produce the same
 * **result**, even where the mechanism differs.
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
        assertEquals(1, outcome.served)
        assertEquals(0, outcome.skipped)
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

    // --- rule 3a: a FAILED fetch never widens trust ---------------------------------------------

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
        // A captive portal / error page / broken JSON is a refusal, not a partial read.
        for (body in listOf("", "   ", "<html>", "[{", "not json", "{\"keys\":\"nope\"}")) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, body)))
            val f = fetcher(transport)
            val failed = f.refresh()
            assertTrue("body='$body' must not be accepted, got $failed", failed is OrgKeyFetchOutcome.Failed)
            assertTrue("body='$body' trusted something", f.cachedKeys().isEmpty())
        }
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

    // --- rule 3b: a shorter/partial answer is not a revocation (iOS R6) + per-row leniency ------

    @Test
    fun anObjectWithoutAKeysArrayIsAValidNothingPublishedAnswer() {
        // iOS parity: a host that answers `{}` while the route is being rolled out is "nothing
        // published", not an error — and it changes nothing, so it can never revoke.
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(200, "{}"),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val outcome = f.refresh(nowSec = now + 5000)
        assertTrue("expected a valid answer, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        outcome as OrgKeyFetchOutcome.Fetched
        assertEquals(0, outcome.served)
        assertTrue("an empty answer revokes nothing", outcome.added.isEmpty() && outcome.replaced.isEmpty())
        assertEquals("the key must still be trusted", listOf(1), f.cachedKeys().map { it.keyId })
    }

    @Test
    fun anEmptyKeyListChangesNothing() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
                DeviceApiHttpResult(200, deskBody()),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val outcome = f.refresh(nowSec = now + 5000) as OrgKeyFetchOutcome.Fetched
        assertEquals(0, outcome.served)
        assertEquals("an empty answer is not a revocation", listOf(1), f.cachedKeys().map { it.keyId })
    }

    @Test
    fun aShorterAnswerDoesNotRevokeAPreviouslyFetchedKey() {
        // iOS R6: "the server returned fewer keys" is not "forget the key that signed the closing gate".
        val otherPk = Ed25519Crypto.publicKeyFromSeed(testKey().publicKey.copyOf()).toLowerHex()
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId), keyEntry(5, otherPk))),
                DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId))),
            ),
        )
        val f = fetcher(transport)
        f.refresh()
        val second = f.refresh(nowSec = now + 5000) as OrgKeyFetchOutcome.Fetched
        assertEquals("only one row was served", 1, second.served)
        assertEquals("both ids stay trusted", listOf(1, 5), f.cachedKeys().map { it.keyId }.sorted())
    }

    @Test
    fun oneUnusableRowCostsOnlyItself() {
        // iOS parity: a row with a 63-hex pk is skipped; the desk's good row is still admitted.
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(
                    200,
                    deskBody(keyEntry(1, deskPk, deskSrcId), keyEntry(2, deskPk.dropLast(1))),
                ),
            ),
        )
        val f = fetcher(transport)
        val outcome = f.refresh()
        assertTrue("the good row must survive a bad row, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
        outcome as OrgKeyFetchOutcome.Fetched
        assertEquals(1, outcome.served)
        assertEquals(1, outcome.skipped)
        assertEquals(listOf(1), outcome.keys.map { it.keyId })
    }

    @Test
    fun aSrcIdThatDoesNotMatchThePublicKeyCostsOnlyItsRow() {
        val transport = FakeTransport(
            mutableListOf(
                DeviceApiHttpResult(
                    200,
                    deskBody(keyEntry(1, deskPk, "0123456789abcdef"), keyEntry(2, deskPk, deskSrcId)),
                ),
            ),
        )
        val outcome = fetcher(transport).refresh() as OrgKeyFetchOutcome.Fetched
        assertEquals("the mis-bound row is skipped", 1, outcome.skipped)
        assertEquals(listOf(2), outcome.keys.map { it.keyId })

        // ...and with nothing else in the body, the phone simply trusts nothing new.
        val only = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, "0123456789abcdef")))),
        )
        val f = fetcher(only)
        val none = f.refresh()
        assertTrue(none is OrgKeyFetchOutcome.Fetched)
        assertEquals(0, (none as OrgKeyFetchOutcome.Fetched).served)
        assertEquals(1, none.skipped)
        assertTrue("a mis-bound row must never enter the trust set", f.cachedKeys().isEmpty())
    }

    @Test
    fun keyIdsOutsideTheSpecRangeAreSkipped() {
        for (id in listOf(0, 9, 255, -1)) {
            val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(id, deskPk)))))
            val f = fetcher(transport)
            val outcome = f.refresh()
            assertTrue("key_id=$id must be an answer, got $outcome", outcome is OrgKeyFetchOutcome.Fetched)
            assertEquals("key_id=$id served", 0, (outcome as OrgKeyFetchOutcome.Fetched).served)
            assertTrue("key_id=$id trusted", f.cachedKeys().isEmpty())
        }
    }

    @Test
    fun aDuplicateKeyIdKeepsTheLastRow() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk), keyEntry(1, demoPk)))),
        )
        val outcome = fetcher(transport).refresh() as OrgKeyFetchOutcome.Fetched
        assertEquals(1, outcome.served)
        assertEquals("last row wins, as in the store", demoPk, outcome.keys.single().publicKey.toLowerHex())
    }

    @Test
    fun aTtlTheClientCannotUseFallsBackToTheDefault() {
        val transport = FakeTransport(
            mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk), ttlSec = 999_999))),
        )
        val outcome = fetcher(transport).refresh() as OrgKeyFetchOutcome.Fetched
        assertEquals("an absurd ttl must not cost the phone the keys", 1, outcome.served)
        assertEquals(OrgKeysContract.DEFAULT_TTL_SEC, outcome.ttlSec)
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

    // --- rules 2 + 4 together: the fetched key is what makes a real frame verify ----------------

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
    fun aFetchedKeyTakesTheSlotFromTheBundledKeyButDoesNotDeleteIt() {
        // Rule 5 / iOS R7, at the store level: the fetched key owns key_id 1, the bundled demo key stays
        // in the table (so a later fetched set that drops the id restores it) but no longer wins.
        val demoKey = OrganizerKey(1, demoPk.hexToBytes(), "Demo Organizer")
        val store = OrgKeyStore(listOf(demoKey))
        val transport = FakeTransport(mutableListOf(DeviceApiHttpResult(200, deskBody(keyEntry(1, deskPk, deskSrcId)))))
        val f = fetcher(transport)
        val change = store.trustFetched((f.refresh() as OrgKeyFetchOutcome.Fetched).keys)

        assertEquals(listOf(1), change.added.map { it.keyId })
        assertEquals("the bundled table is not deleted", listOf(demoKey), store.all())
        assertEquals("but the fetched key owns the slot", deskPk, store.publicKeysById()[1]?.toLowerHex())
        assertEquals(deskSrcId, Ed25519Crypto.orgSrcId(deskPk.hexToBytes()).toHex())
    }
}

/** Local mirror of the store's hex helper so the assertions read the same as the production code. */
private fun ByteArray.toHex(): String = toLowerHex()
