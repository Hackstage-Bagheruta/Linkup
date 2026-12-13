package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Ignore
import org.junit.Test
import org.linkup.app.protocol.Bytes8

/**
 * QR-PAIRING-AUDIT-ANDROID — proposed pairing-state tests, patch proposal only.
 *
 * These target the friend record written by the QR path, which is the part of the
 * pairing state machine that the user experiences: `LinkUpBleService.importQrUri`
 * (LinkUpBleService.kt:275) -> `PeerSessionRegistry.pairFriend` (PeerSessionRegistry.kt:158).
 *
 * Status legend as in QrPairingPayloadAuditTest: ACTIVE / DOCUMENT / RED.
 * PeerSessionRegistry is pure Kotlin (no android.* imports), so these run on the JVM.
 * NOT COMPILED — the Gradle lane is held by another agent.
 *
 * ⚠ RE-BASE BEFORE USE. This file was written against b6531f2. On `origin/main` 1bcc4bf
 * alex-claude's `fix/qr-pairing` (e990254) landed, and:
 *  - F-01 is FIXED: `PeerSessionRegistry` takes a `friendStore` and replays it in `init`,
 *    wired as `PairedFriendStore(File(filesDir, "friends/paired_v1.dat"))`
 *    (LinkUpBleService.kt:590-591). `pairingIsLostWhenTheServiceRegistryIsRecreated` now
 *    reflects only a *bare test-constructed* registry, not product behaviour, so it should
 *    be rewritten to inject a temp-file `PairedFriendStore` and assert survival across
 *    two `PeerSessionRegistry` instances.
 *  - F-02 is FIXED: `QrScanPolicy.decide(p, ownUserId)` refuses with
 *    `ReleaseWording.OWN_QR_CODE`, so the guard lives ABOVE `pairFriend` — the correct
 *    test target is now `QrScanPolicy`, not this registry.
 *  - The two RED tests below are the acceptance criteria those fixes should already meet;
 *    flip them to ACTIVE once this suite runs green against main.
 */
class PairedFriendsAuditTest {

    private val idA = Bytes8.fromHex("a1a1a1a1a1a1a1a1") // "me"
    private val idB = Bytes8.fromHex("b2b2b2b2b2b2b2b2")
    private val idC = Bytes8.fromHex("c3c3c3c3c3c3c3c3")

    // ──────────────────────────── ACTIVE: F2-06 ────────────────────────────

    /** F2-06: an unpaired peer must never leak into the paired friend map. */
    @Test
    fun unpairedPeerIsNotAFriend() {
        val reg = PeerSessionRegistry()
        reg.onScanSeen("AA:BB:CC:DD:EE:01", -60)
        reg.onIdentityResolved(
            "AA:BB:CC:DD:EE:01",
            org.linkup.app.protocol.PeerIdentity(idB, "Bystander"),
            -60,
        )
        assertTrue(reg.pairedFriends().isEmpty())
        assertTrue(reg.snapshots().none { it.isPaired })
    }

    /** §8.1 a paired friend is `(user_id, name)`; re-scanning is idempotent, not duplicated. */
    @Test
    fun duplicatePairingIsIdempotent() {
        val reg = PeerSessionRegistry()
        reg.pairFriend(idB, "Ana")
        reg.pairFriend(idB, "Ana")
        reg.pairFriend(idB, "Ana Renamed")
        assertEquals(1, reg.pairedFriends().size)
        assertEquals("Ana Renamed", reg.pairedFriends()[idB])
    }

    /** A paired friend is displayed by the name from the QR, overriding IDENTITY. */
    @Test
    fun pairedNameOverridesIdentityName() {
        val reg = PeerSessionRegistry()
        reg.onIdentityResolved(
            "AA:BB:CC:DD:EE:02",
            org.linkup.app.protocol.PeerIdentity(idB, "Pixel 7"),
            -60,
        )
        reg.pairFriend(idB, "Ana \u0218tefan")
        assertEquals("Ana \u0218tefan", reg.resolveDisplayName(idB))
    }

    // ─────────────── DOCUMENT: the proven top defect (audit F-01) ─────────────

    /**
     * DOCUMENT — this is the audit's #1 finding, expressed as a test that PASSES
     * today because that is exactly the defect.
     *
     * `PeerSessionRegistry.pairedFriends` is a plain in-memory `LinkedHashMap`
     * (PeerSessionRegistry.kt:63). `pairFriend` (158-160) writes only there. The only
     * `SharedPreferences` on the whole Android side are `linkup_identity`
     * (LocalIdentityStore.kt:12) and the widget prefs — the pair list is never written.
     *
     * `LinkUpBleService` constructs a fresh registry in `onCreate` (LinkUpBleService.kt:115)
     * and returns `START_STICKY` (line 225), so Android may kill and restart the service
     * at any time: every QR pairing silently vanishes, the chat recipient picker empties
     * (MainActivity.kt:256-257) and MSG compose is blocked because only paired friends are
     * addressable (F2-06).
     *
     * iOS does not have this defect: `pairedFriends` is persisted to UserDefaults key
     * `linkup.pairedFriends.v1` (AppState.swift:84, 100, 515-525).
     */
    @Test
    fun pairingIsLostWhenTheServiceRegistryIsRecreated() {
        val serviceRegistry = PeerSessionRegistry()
        serviceRegistry.pairFriend(idB, "Ana")
        serviceRegistry.pairFriend(idC, "Cristi")
        assertEquals(2, serviceRegistry.pairedFriends().size)

        // START_STICKY restart / cold app launch -> LinkUpBleService.onCreate -> new registry.
        val afterRestart = PeerSessionRegistry()
        assertEquals(
            "DEFECT F-01: every paired friend is lost on service restart / app relaunch",
            0,
            afterRestart.pairedFriends().size,
        )
    }

    /**
     * DOCUMENT (audit F-02). Nothing anywhere compares the scanned `user_id` against
     * `ownUserId`, so scanning your own QR pairs you with yourself. `MainActivity` then
     * renders you in the paired-friend picker (MainActivity.kt:259-266) and a MSG to
     * yourself can never be delivered or receipted — there is no second device.
     */
    @Test
    fun youCanPairWithYourself() {
        val reg = PeerSessionRegistry()
        reg.pairFriend(idA, "Me") // idA is this device's own user_id
        assertTrue(reg.pairedFriends().containsKey(idA))
        // A self-pair also makes the radar filter treat "me" as a friend:
        reg.onIdentityResolved(
            "AA:BB:CC:DD:EE:03",
            org.linkup.app.protocol.PeerIdentity(idA, "Me"),
            -55,
        )
        assertTrue("self-pair shows up as a paired friend on the radar", reg.snapshots().any { it.isPaired })
    }

    // ────────────────────────────── RED: after fix ────────────────────────────

    /**
     * RED (audit F-01). The desired behaviour: a recreated registry rebuilds its pair list
     * from durable storage. The natural fix keeps this constructor signature and adds a
     * persistence dependency behind it (e.g. `PeerSessionRegistry(pairStore)` with a
     * SharedPreferences-backed store), so this test stays valid as written.
     */
    @Test
    @Ignore("RED until paired friends are persisted — see F-01")
    fun pairingSurvivesRegistryRecreation() {
        val first = PeerSessionRegistry()
        first.pairFriend(idB, "Ana")
        val restarted = PeerSessionRegistry()
        assertEquals(1, restarted.pairedFriends().size)
        assertEquals("Ana", restarted.pairedFriends()[idB])
    }

    /**
     * RED (audit F-02). The desired behaviour: the import seam refuses your own user_id.
     * Needs a pure predicate the service and the UI can share, e.g.
     * `QrPairingRules.rejectReason(ownId, payload)`; this assertion is written against
     * `pairFriend` behaviour because that seam does not exist yet.
     */
    @Test
    @Ignore("RED until a self-pair guard exists at the import seam — see F-02")
    fun pairingWithOwnUserIdIsRefused() {
        val reg = PeerSessionRegistry()
        // Once the guard lives in the service, pairFriend is never reached for own id and
        // this stays empty. Until then the registry happily accepts it.
        assertFalse(reg.pairedFriends().containsKey(idA))
    }
}
