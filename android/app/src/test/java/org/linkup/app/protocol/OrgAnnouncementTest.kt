package org.linkup.app.protocol

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`) item 3: verified-vs-unverified announcements.
 *
 * Every case is real cryptography: the tests sign with an organizer seed, exactly like the desk does,
 * and verify against an [OrgKeyStore] built the same way the app builds it from `org_keys.json`.
 */
class OrgAnnouncementTest {

    private val orgSeed = ByteArray(32) { 42 }
    private val otherSeed = ByteArray(32) { 43 }
    private val orgPub = Ed25519Crypto.publicKeyFromSeed(orgSeed)
    private val keyId = 3
    private val keys = OrgKeyStore(listOf(OrganizerKey(keyId, orgPub, "Desk")))

    private fun signed(
        priority: Int = 2,
        zoneId: Int? = 5,
        createdAt: Long = 1_797_100_000L,
        title: String = "Main stage full",
        body: String = "Use the garden entrance for 20 minutes.",
        seed: ByteArray = orgSeed,
    ): JSONObject {
        val preimage = OrgAnnouncementContract.signedBytes(priority, zoneId, createdAt, title, body)
        val sig = Ed25519Crypto.sign(seed, preimage).toLowerHex()
        return JSONObject()
            .put("id", "ann-0001")
            .put("priority", priority)
            .put("zone_id", if (zoneId == null) JSONObject.NULL else zoneId)
            .put("created_at", createdAt)
            .put("title", title)
            .put("body", body)
            .put("key_id", keyId)
            .put("sig", sig)
    }

    @Test
    fun preimageIsFixedWidthAndFieldOrdered() {
        val bytes = OrgAnnouncementContract.signedBytes(2, 5, 1_797_100_000L, "t", "b")
        assertEquals(83, bytes.size)
        assertEquals(OrgAnnouncementContract.PREIMAGE_LEN, bytes.size)
        assertEquals("linkup-ann-v1", String(bytes.copyOfRange(0, 13), Charsets.US_ASCII))
        assertEquals(2, bytes[13].toInt())
        assertEquals(5, bytes[14].toInt())
        // No zone is encoded as 0xFF so it can never collide with a real zone id.
        assertEquals(OrgAnnouncementContract.ZONE_NONE, OrgAnnouncementContract.signedBytes(2, null, 1L, "t", "b")[14].toInt() and 0xFF)
        // A different title changes the preimage even at the same length.
        assertFalse(
            OrgAnnouncementContract.signedBytes(2, 5, 1L, "aaa", "b").contentEquals(
                OrgAnnouncementContract.signedBytes(2, 5, 1L, "aab", "b"),
            ),
        )
    }

    @Test
    fun aProperlySignedAnnouncementVerifies() {
        val announcement = OrgAnnouncementContract.parse(signed())!!
        val result = OrgAnnouncementContract.verify(announcement, keys)
        assertTrue(result is OrgAnnouncementContract.Verify.Valid)
        assertEquals(keyId, (result as OrgAnnouncementContract.Verify.Valid).key.keyId)
        assertTrue(OrgAnnouncementContract.wantsBanner(announcement))
    }

    @Test
    fun tamperedOrUnknownSignerIsRejected() {
        // Another key signs the same text: bad_signature, not "looks fine".
        val wrongSigner = OrgAnnouncementContract.parse(signed(seed = otherSeed))!!
        assertEquals(
            OrgAnnouncementContract.REASON_BAD_SIGNATURE,
            (OrgAnnouncementContract.verify(wrongSigner, keys) as OrgAnnouncementContract.Verify.Invalid).reason,
        )
        // Signed by key 3 but presented as key 4 -> unknown_key (no such table entry).
        val unknownKey = OrgAnnouncementContract.parse(signed().put("key_id", 4))!!
        assertEquals(
            OrgAnnouncementContract.REASON_UNKNOWN_KEY,
            (OrgAnnouncementContract.verify(unknownKey, keys) as OrgAnnouncementContract.Verify.Invalid).reason,
        )
        // Edited body after signing: the signature covers it.
        val editedBody = OrgAnnouncementContract.parse(signed().put("body", "Everything is fine."))!!
        assertEquals(
            OrgAnnouncementContract.REASON_BAD_SIGNATURE,
            (OrgAnnouncementContract.verify(editedBody, keys) as OrgAnnouncementContract.Verify.Invalid).reason,
        )
        // An empty key table (a build with `org_keys.json` = []) accepts nothing.
        assertEquals(
            OrgAnnouncementContract.REASON_UNKNOWN_KEY,
            (OrgAnnouncementContract.verify(announcementFor(signed()), OrgKeyStore()) as OrgAnnouncementContract.Verify.Invalid).reason,
        )
    }

    @Test
    fun shapeRejectsUnusableItems() {
        assertNull(OrgAnnouncementContract.parse(null))
        assertNull(OrgAnnouncementContract.parse(signed().put("id", "")))
        assertNull(OrgAnnouncementContract.parse(signed().put("priority", 3)))
        assertNull(OrgAnnouncementContract.parse(signed().put("priority", 0)))
        assertNull(OrgAnnouncementContract.parse(signed().put("created_at", 0)))
        assertNull(OrgAnnouncementContract.parse(signed().put("title", "")))
        assertNull(OrgAnnouncementContract.parse(signed().put("title", "x".repeat(OrgAnnouncementContract.MAX_TITLE_CHARS + 1))))
        assertNull(OrgAnnouncementContract.parse(signed().put("body", "x".repeat(OrgAnnouncementContract.MAX_BODY_CHARS + 1))))
        assertNull(OrgAnnouncementContract.parse(signed().put("key_id", 0)))
        assertNull(OrgAnnouncementContract.parse(signed().put("key_id", 9)))
        assertNull(OrgAnnouncementContract.parse(signed().put("sig", "abcd")))
        assertNull(OrgAnnouncementContract.parse(signed().put("sig", "zz".repeat(64))))
        assertNull(OrgAnnouncementContract.parse(signed().put("zone_id", 99)))
    }

    @Test
    fun pageKeepsVerifiedItemsDropsTheRestAndAdvancesSince() {
        val good = signed(createdAt = 1_797_100_100L)
        val badSig = signed(createdAt = 1_797_100_200L, seed = otherSeed).put("id", "ann-0002")
        val stale = signed(createdAt = 1_797_100_000L).put("id", "ann-0003")
        val body = JSONObject()
            .put("announcements", org.json.JSONArray().put(good).put(badSig).put(stale))
        val page = OrgAnnouncementContract.decodePage(body, keys, sinceSec = 1_797_100_000L)

        assertEquals(1, page.announcements.size)
        assertEquals("ann-0001", page.announcements.single().id)
        // One reject per ignored item: the bad signature and the stale row.
        assertEquals(listOf(OrgAnnouncementContract.REASON_BAD_SIGNATURE, OrgAnnouncementContract.REASON_STALE), page.rejected)
        // The cursor advances over every row seen, so a repeated poll cannot loop on a rejected one.
        assertEquals(1_797_100_200L, page.nextSinceSec)
        assertTrue(page.responded)
    }

    @Test
    fun pageDedupsByIdAndRespectsTheCursor() {
        val body = JSONObject().put("announcements", org.json.JSONArray().put(signed(createdAt = 1_797_100_100L)))
        val first = OrgAnnouncementContract.decodePage(body, keys, sinceSec = 0L)
        assertEquals(1, first.announcements.size)

        val repeat = OrgAnnouncementContract.decodePage(body, keys, sinceSec = first.nextSinceSec)
        assertTrue("a row already at the cursor is dropped", repeat.announcements.isEmpty())
        assertEquals(
            listOf(OrgAnnouncementContract.REASON_STALE),
            repeat.rejected,
        )

        val seen = OrgAnnouncementContract.decodePage(
            body,
            keys,
            sinceSec = 0L,
            seenIds = setOf("ann-0001"),
        )
        assertTrue("an id already shown is dropped", seen.announcements.isEmpty())
        assertTrue(seen.rejected.isEmpty())
    }

    @Test
    fun onlyPriorityTwoWantsABanner() {
        val normal = OrgAnnouncementContract.parse(signed(priority = 1))!!
        val urgent = OrgAnnouncementContract.parse(signed(priority = 2))!!
        assertFalse(OrgAnnouncementContract.wantsBanner(normal))
        assertTrue(OrgAnnouncementContract.wantsBanner(urgent))
    }

    @Test
    fun missingBodyIsNotAResponse() {
        val page = OrgAnnouncementContract.decodePage(null, keys, sinceSec = 7L)
        assertFalse(page.responded)
        assertTrue(page.announcements.isEmpty())
        assertEquals(7L, page.nextSinceSec)
    }

    private fun announcementFor(obj: JSONObject): OrgAnnouncement = OrgAnnouncementContract.parse(obj)!!
}
