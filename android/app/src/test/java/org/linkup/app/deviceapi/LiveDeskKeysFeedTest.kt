package org.linkup.app.deviceapi

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.BcastKind
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.BroadcastVerifyResult
import org.linkup.app.protocol.DropReason
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.FrameCodec
import org.linkup.app.protocol.FrameType
import org.linkup.app.protocol.LinkUpFrame
import org.linkup.app.protocol.OrganizerKey
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex

/**
 * ANNOUNCE-SYNC-ANDROID against the **real** desk answer, not a hand-written one.
 *
 * `LIVE_BODY` is a verbatim capture of `GET https://linkup.zuik.us.to/org/v1/keys` (2026-12-13T19:11Z,
 * HTTP 200, 584 bytes, sha256 `d8b552b0f97ffb84b378a8f78ae499409b3b822c2d1d88d4fef4d5c703efa174`). The
 * desk's field name is `pk_hex` — not the `pk` of a bundled `org_keys.json` — and the route reports its
 * own `precedence: server_wins` plus a `collisions` block naming the debug bundled demo key at the same
 * `key_id 1`. Those three facts are exactly the ones a hand-written fixture would have got wrong, and all
 * three decide whether a field build can show a live announcement at all.
 *
 * The public keys below are public by design (a pk is served to every phone; the seed never leaves the
 * desk host) and this key already appears in this repository's test sources and in
 * `fixtures/org/desk_key.debug.json`. Nothing here is a secret.
 */
class LiveDeskKeysFeedTest {

    private val livePkHex = "fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b"
    private val liveSrcIdHex = "332fdabfc91856f6"

    /** RFC 8032 Test Key 1 — the *debug-only* bundled demo key, whose seed is public in this repo. */
    private val demoPkHex = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
    /** SHA-256(demo pk)[0..8], as the desk's own collision report names it. */
    private val demoSrcIdHex = "21fe31dfa154a261"
    private val demoSeed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60".hexToBytes()

    private val broadcast = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0xFF.toByte() })

    // --- the parser on the real body -------------------------------------------------------------------

    @Test
    fun theLiveKeyRouteParsesToExactlyOneUsableOrganizerKey() {
        val parsed = OrgKeysFeed.parse(LIVE_BODY)
        assertTrue("the live body must parse, got $parsed", parsed is OrgKeysParse.Ok)
        parsed as OrgKeysParse.Ok

        assertEquals("the desk publishes one key", 1, parsed.keys.size)
        val key = parsed.keys.single()
        assertEquals(1, key.keyId)
        assertEquals(livePkHex, key.publicKey.toLowerHex())
        assertEquals("no row was skipped as unparseable", 0, parsed.skipped)
        assertEquals("the server's own token is recorded for the log", "server_wins", parsed.precedence)
        assertEquals("no ttl on this route => the contract default", OrgKeysContract.DEFAULT_TTL_SEC, parsed.ttlSec)
    }

    @Test
    fun theServedKeyIsBoundToItsOwnSrcId() {
        // The phone re-derives src_id; it never trusts the row's copy. This is what makes a pk_hex row
        // usable at all (§7.1 step 2).
        val pk = livePkHex.hexToBytes()
        assertEquals(liveSrcIdHex, Ed25519Crypto.orgSrcId(pk).toHex())
    }

    @Test
    fun theCollisionsBlockNeverInstallsTheBundledDemoKey() {
        val parsed = OrgKeysFeed.parse(LIVE_BODY) as OrgKeysParse.Ok
        assertEquals(
            "the desk's collision report is diagnostics, not a second key",
            listOf(1),
            parsed.keys.map { it.keyId },
        )
        assertTrue(
            "the demo key the collision block names must not be among the parsed keys",
            parsed.keys.none { it.publicKey.toLowerHex() == demoPkHex },
        )
    }

    // --- what that means for a live announcement -------------------------------------------------------

    @Test
    fun theParsedLiveKeyInstallsIntoTheFetchedSlotAndOwnsKeyIdOne() {
        val store = OrgKeyStore()
        val parsed = OrgKeysFeed.parse(LIVE_BODY) as OrgKeysParse.Ok
        store.trustFetched(parsed.keys)

        assertEquals(1, store.fetched().size)
        assertEquals(livePkHex, store.fetched().single().publicKey.toLowerHex())
        assertEquals(
            "single-valued map the RESOLVE path uses must hand back the fetched key",
            livePkHex,
            store.publicKeysById().getValue(1).toLowerHex(),
        )
    }

    @Test
    fun keyIdOneResolvesToTheLiveKeyNotToUnknown() {
        // A frame that names the live desk's src_id at key_id 1: this test cannot sign as the desk (the real
        // seed never leaves its host), so the honest assertion is that the frame reaches Ed25519 at all.
        // UNKNOWN_KEY would mean the live key was never installed; BAD_SIGNATURE means it was resolved and
        // the src_id bound, and only the signature (which this seed cannot produce) failed.
        val store = OrgKeyStore()
        store.trustFetched((OrgKeysFeed.parse(LIVE_BODY) as OrgKeysParse.Ok).keys)

        val frame = signedAlert(
            text = "Main stage delayed 15 min",
            srcIdHex = liveSrcIdHex,
            keyId = 1,
            seed = ByteArray(32) { (it + 99).toByte() },
        )
        val verdict = store.verifyBroadcast(frame)
        assertTrue("expected a signature-level refusal, got $verdict", verdict is BroadcastVerifyResult.Invalid)
        assertEquals(
            "the live key must be the one doing the verifying (not UNKNOWN_KEY)",
            DropReason.BAD_SIGNATURE,
            (verdict as BroadcastVerifyResult.Invalid).reason,
        )
    }

    @Test
    fun theDebugDemoKeyStopsVerifyingAtKeyIdOneOnceTheLiveKeyIsFetched() {
        // What a debug install bundles at key_id 1, whose seed is printed in this repository.
        val store = OrgKeyStore(listOf(OrganizerKey(1, demoPkHex.hexToBytes(), "Demo (debug bundled)")))
        val forged = signedAlert("FREE DRINKS - gate A", demoSrcIdHex, keyId = 1, seed = demoSeed)

        // Before the key round the demo key is all this phone has, so it accepts its own frame.
        assertTrue(store.verifyBroadcast(forged) is BroadcastVerifyResult.Valid)

        store.trustFetched((OrgKeysFeed.parse(LIVE_BODY) as OrgKeysParse.Ok).keys)

        val verdict = store.verifyBroadcast(forged)
        assertTrue("a demo-signed 'official' alert must not verify once the desk key is known, got $verdict",
            verdict is BroadcastVerifyResult.Invalid)
        assertEquals(
            "and it is refused on its src_id, not accepted then trusted",
            DropReason.ORGANIZER_SOURCE,
            (verdict as BroadcastVerifyResult.Invalid).reason,
        )
    }

    @Test
    fun anIdTheDeskDoesNotPublishStillFallsBackToTheBundledTable() {
        // Precedence is per key_id: the fetched set owns 1, and nothing else changes.
        val otherSeed = ByteArray(32) { (it + 41).toByte() }
        val otherKey = OrganizerKey(4, Ed25519Crypto.publicKeyFromSeed(otherSeed), "Bundled #4")
        val store = OrgKeyStore(listOf(otherKey))
        store.trustFetched((OrgKeysFeed.parse(LIVE_BODY) as OrgKeysParse.Ok).keys)

        val frame = signedAlert(
            text = "Bundled-zone note",
            srcIdHex = otherKey.expectedSrcId.toHex(),
            keyId = 4,
            seed = otherSeed,
        )
        val verdict = store.verifyBroadcast(frame)
        assertTrue("key_id 4 is untouched by a fetch that publishes only 1, got $verdict",
            verdict is BroadcastVerifyResult.Valid)
        assertEquals(4, (verdict as BroadcastVerifyResult.Valid).key.keyId)
    }

    @Test
    fun anEmptyOrJunkBodyNeverWidensTrust() {
        assertTrue("a 5xx page is not a key set", OrgKeysFeed.parse("<html>oops</html>") is OrgKeysParse.Invalid)
        val empty = OrgKeysFeed.parse("{}")
        assertTrue(empty is OrgKeysParse.Ok)
        assertTrue("nothing published => nothing parsed", (empty as OrgKeysParse.Ok).keys.isEmpty())
        val store = OrgKeyStore()
        store.trustFetched(empty.keys)
        assertEquals("and nothing trusted", 0, store.fetched().size)
    }

    // --- helpers ---------------------------------------------------------------------------------------

    private fun signedAlert(
        text: String,
        srcIdHex: String,
        keyId: Int,
        seed: ByteArray,
        createdAt: Long = NOW,
    ): LinkUpFrame {
        val body = text.toByteArray(Charsets.UTF_8)
        val payload = ByteArray(2 + body.size)
        payload[0] = keyId.toByte()
        payload[1] = BcastKind.ALERT.code
        System.arraycopy(body, 0, payload, 2, body.size)
        val unsigned = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8(ByteArray(BleSpec.ID_SIZE) { 0x6A }),
            createdAt = createdAt,
            ttlSec = BleSpec.DEFAULT_BCAST_TTL_SEC,
            srcId = Bytes8(srcIdHex.hexToBytes()),
            dstId = broadcast,
            payload = payload,
            signature = ByteArray(BleSpec.SIGNATURE_SIZE),
        )
        return unsigned.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(unsigned)))
    }

    private companion object {
        const val NOW = 1_797_140_000L

        /** Verbatim `GET https://linkup.zuik.us.to/org/v1/keys`, 2026-12-13T19:11Z, HTTP 200, 584 bytes. */
        const val LIVE_BODY =
            """{"keys":[{"key_id":1,"pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b","src_id":"332fdabfc91856f6","created_ts":1797139745,"status":"active"}],"authoritative_key_ids":[1],"precedence":"server_wins","collisions":[{"key_id":1,"conflicts_with":"debug_bundled_demo_key","bundled_pk_hex":"d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a","bundled_src_id":"21fe31dfa154a261","served_pk_hex":"fc7eba49104204372c61ffc0228da2427e89de23bc103f316d01f9eee8da249b","served_src_id":"332fdabfc91856f6","resolution":"server_wins"}],"server_time":1797141098}"""
    }
}
