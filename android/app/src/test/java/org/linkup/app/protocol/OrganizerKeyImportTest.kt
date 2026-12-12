package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * AUDIT-2 (e9d18722) Android: an organizer key scanned from a QR code must never be added silently.
 *
 * Covers:
 *  - a new key is only staged (confirmation required) and the key table stays empty until confirmed;
 *  - the prompt shows the organizer label and the key fingerprint (first 8 hex of the pk);
 *  - cancel keeps both the in-memory table and the persisted set unchanged;
 *  - a different pk under an existing key_id is an explicit replace (never a silent overwrite);
 *  - re-scanning the same key is a harmless no-op;
 *  - confirmed imports survive a restart (persisted JSON reloaded by a fresh coordinator).
 */
class OrganizerKeyImportTest {

    private val pkA = ByteArray(32) { (0xA0 + it).toByte() }
    private val pkB = ByteArray(32) { (0xB0 + it).toByte() }

    /** In-memory persistence seam so the tests never touch the filesystem. */
    private class FakePersistence(initial: List<OrganizerKey> = emptyList()) : OrgKeyPersistence {
        var saved: List<OrganizerKey> = initial
        var saveCount = 0

        override fun loadImported(): List<OrganizerKey> = saved

        override fun saveImported(keys: List<OrganizerKey>) {
            saved = keys
            saveCount += 1
        }
    }

    private fun coordinator(
        store: OrgKeyStore = OrgKeyStore(),
        persistence: OrgKeyPersistence = FakePersistence(),
    ): OrganizerKeyImportCoordinator = OrganizerKeyImportCoordinator(store, persistence)

    @Test
    fun scannedOrganizerKeyIsStagedUntilConfirmed() {
        val store = OrgKeyStore()
        val persistence = FakePersistence()
        val import = coordinator(store, persistence)

        val event = import.requestImport(keyId = 2, publicKey = pkA, label = "Main Org")

        val confirmation = event as OrgKeyImportEvent.NeedsConfirmation
        assertEquals("Add this organizer?", confirmation.prompt.title)
        assertEquals("Add", confirmation.prompt.confirmLabel)
        assertFalse(confirmation.prompt.isReplacement)
        assertTrue(confirmation.prompt.message.contains("\"Main Org\""))
        assertTrue(
            "prompt must show the key fingerprint so the attendee can compare it",
            confirmation.prompt.message.contains(OrgKeyFingerprint.of(pkA)),
        )
        assertEquals("a0a1a2a3", OrgKeyFingerprint.of(pkA))

        assertNotNull(import.pending)
        assertNull("nothing may be trusted before the attendee confirms", store.get(2))
        assertEquals(0, persistence.saveCount)
    }

    @Test
    fun confirmAddsTheKeyAndPersistsIt() {
        val store = OrgKeyStore()
        val persistence = FakePersistence()
        val import = coordinator(store, persistence)

        import.requestImport(keyId = 2, publicKey = pkA, label = "Main Org")
        val applied = import.confirmPending() as OrgKeyImportEvent.Applied

        assertFalse(applied.isError)
        assertEquals("Added organizer: Main Org.", applied.message)
        assertNull(import.pending)
        assertEquals("Main Org", store.get(2)?.label)
        assertTrue(store.get(2)!!.publicKey.contentEquals(pkA))
        assertEquals(1, persistence.saveCount)
        assertEquals(listOf(2), persistence.saved.map { it.keyId })
    }

    @Test
    fun cancelLeavesStoreAndPersistenceUntouched() {
        val store = OrgKeyStore()
        val persistence = FakePersistence()
        val import = coordinator(store, persistence)

        import.requestImport(keyId = 2, publicKey = pkA, label = "Main Org")
        assertTrue(import.cancelPending())

        assertNull(import.pending)
        assertNull(store.get(2))
        assertEquals(0, persistence.saveCount)
        assertTrue(persistence.saved.isEmpty())
        // A second cancel is a harmless no-op.
        assertFalse(import.cancelPending())
    }

    @Test
    fun differentKeyUnderAnExistingKeyIdIsAnExplicitReplace() {
        val store = OrgKeyStore(listOf(OrganizerKey(1, pkA, "Festival Team")))
        val persistence = FakePersistence()
        val import = coordinator(store, persistence)

        val event = import.requestImport(keyId = 1, publicKey = pkB, label = "Unknown Poster")
        val confirmation = event as OrgKeyImportEvent.NeedsConfirmation

        assertEquals("Replace this organizer?", confirmation.prompt.title)
        assertEquals("Replace", confirmation.prompt.confirmLabel)
        assertTrue(confirmation.prompt.isReplacement)
        assertTrue(
            "the attendee must be told which organizer is being replaced",
            confirmation.prompt.message.contains("\"Festival Team\""),
        )
        assertTrue(confirmation.prompt.message.contains(OrgKeyFingerprint.of(pkA)))
        assertTrue(confirmation.prompt.message.contains(OrgKeyFingerprint.of(pkB)))

        // Still the original key until the replace is confirmed.
        assertTrue(store.get(1)!!.publicKey.contentEquals(pkA))

        import.confirmPending()
        assertTrue(store.get(1)!!.publicKey.contentEquals(pkB))
        assertEquals("Unknown Poster", store.get(1)?.label)
        assertEquals(1, persistence.saveCount)
    }

    @Test
    fun rescanningTheSameKeyIsANoOp() {
        val store = OrgKeyStore(listOf(OrganizerKey(2, pkA, "Main Org")))
        val persistence = FakePersistence()
        val import = coordinator(store, persistence)

        val event = import.requestImport(keyId = 2, publicKey = pkA, label = "Main Org")

        val applied = event as OrgKeyImportEvent.Applied
        assertEquals("Organizer \"Main Org\" is already added.", applied.message)
        assertFalse(applied.isError)
        assertNull(import.pending)
        assertEquals(0, persistence.saveCount)
    }

    @Test
    fun storeFullRejectsANewKeyWithoutADialog() {
        val bundled = (0 until BleSpec.MAX_ORG_KEYS).map {
            OrganizerKey(it, ByteArray(32) { b -> (b + it).toByte() }, "Org $it")
        }
        val store = OrgKeyStore(bundled)
        val import = coordinator(store, FakePersistence())

        val event = import.requestImport(keyId = 200, publicKey = pkA, label = "One Too Many")

        val applied = event as OrgKeyImportEvent.Applied
        assertTrue(applied.isError)
        assertEquals("Too many organizers saved on this phone.", applied.message)
        assertNull(import.pending)
        assertEquals(BleSpec.MAX_ORG_KEYS, store.all().size)
    }

    @Test
    fun confirmedImportSurvivesRestart() {
        val persistence = FakePersistence()

        // First run: attendee confirms the organizer key.
        val firstStore = OrgKeyStore()
        val firstRun = coordinator(firstStore, persistence)
        firstRun.requestImport(keyId = 3, publicKey = pkB, label = "Stage Crew")
        firstRun.confirmPending()

        // Second run: a fresh coordinator (new process) restores it from persistence.
        val restartedStore = OrgKeyStore()
        OrganizerKeyImportCoordinator(restartedStore, persistence).restoreImported()

        val restored = restartedStore.get(3)
        assertNotNull("imported organizer keys must survive a restart", restored)
        assertEquals("Stage Crew", restored!!.label)
        assertTrue(restored.publicKey.contentEquals(pkB))
        assertEquals(restored.expectedSrcId, Ed25519Crypto.orgSrcId(pkB))
    }

    @Test
    fun filePersistenceRoundTripsThroughJson() {
        val dir = kotlin.io.path.createTempDirectory("linkup-orgkeys").toFile()
        try {
            val file = java.io.File(dir, "orgkeys/imported_v1.json")
            val store = FileOrgKeyPersistence(file)
            assertTrue("missing file loads as empty", store.loadImported().isEmpty())

            store.saveImported(listOf(OrganizerKey(2, pkA, "Main Org"), OrganizerKey(4, pkB, "Stage")))

            val reloaded = FileOrgKeyPersistence(file).loadImported()
            assertEquals(listOf(2, 4), reloaded.map { it.keyId })
            assertEquals("Main Org", reloaded[0].label)
            assertTrue(reloaded[1].publicKey.contentEquals(pkB))

            // A restore through the coordinator then verifies broadcasts with the persisted key.
            val restartedStore = OrgKeyStore()
            OrganizerKeyImportCoordinator(restartedStore, FileOrgKeyPersistence(file)).restoreImported()
            assertEquals("Main Org", restartedStore.get(2)?.label)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun confirmedKeyVerifiesSignedOrganizerBroadcast() {
        // End-to-end: confirm an imported key, then a real Ed25519-signed BCAST must verify.
        val seed = ByteArray(32) { (it + 7).toByte() }
        val pk = Ed25519Crypto.publicKeyFromSeed(seed)
        val store = OrgKeyStore()
        val import = coordinator(store)
        import.requestImport(keyId = 2, publicKey = pk, label = "Main Org")
        import.confirmPending()

        // BCAST payload = key_id (u8) || kind (u8) || body
        val payload = byteArrayOf(0x02, BcastKind.ALERT.code) + "Doors open".toByteArray(Charsets.UTF_8)
        val frame = LinkUpFrame(
            type = FrameType.BCAST,
            msgId = Bytes8(ByteArray(8) { 0x22 }),
            createdAt = 1_797_064_800L,
            ttlSec = 1800,
            srcId = Ed25519Crypto.orgSrcId(pk),
            dstId = BleSpec.BROADCAST_ID,
            payload = payload,
        )
        val signed = frame.copy(signature = Ed25519Crypto.sign(seed, FrameCodec.signedBytes(frame)))
        val result = store.verifyBroadcast(signed)
        assertTrue("confirmed key must verify its broadcasts", result is BroadcastVerifyResult.Valid)
    }
}
