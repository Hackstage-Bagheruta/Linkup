package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ORG-ANDROID (task `4971d189`): `POST /device/v1/enroll`, the one-time proof that this install
 * holds the private key for the pubkey it uses as its bearer token
 * (`docs/ops/ORGANIZER-PLATFORM.md` §5.0 @ d67ef9d).
 *
 * Signed bytes are exactly `"linkup-device-enroll-v1" || pubkey(32)` = **55 bytes**, Ed25519 pure,
 * with no timestamp, no nonce and no frame header. The ASCII domain keeps the signature
 * domain-separated from LOW-6 frames (`header || payload`) and from the HEAT uplink
 * (`"linkup-heat-up-v1" || …`), so neither can be replayed as the other.
 */
class OrgEnrollTest {

    private val seed32 = ByteArray(32) { (0x30 + it).toByte() }
    private val pub32 = Ed25519Crypto.publicKeyFromSeed(seed32)

    @Test
    fun preimageIsDomainStringPlusPublicKey() {
        val preimage = OrgEnroll.preimage(pub32)
        assertEquals(55, preimage.size)
        assertEquals(OrgEnroll.PREIMAGE_LEN, preimage.size)
        assertEquals("linkup-device-enroll-v1", OrgEnroll.DOMAIN)
        assertEquals(23, OrgEnroll.DOMAIN.toByteArray(Charsets.US_ASCII).size)

        val domain = String(preimage.copyOfRange(0, 23), Charsets.US_ASCII)
        assertEquals("linkup-device-enroll-v1", domain)
        assertTrue(preimage.copyOfRange(23, 55).contentEquals(pub32))

        var threw = false
        try {
            OrgEnroll.preimage(ByteArray(31))
        } catch (_: IllegalArgumentException) {
            threw = true
        }
        assertTrue(threw)
    }

    @Test
    fun signatureVerifiesAgainstTheInstallKey() {
        val signature = OrgEnroll.sign(seed32)
        assertEquals(64, signature.size)
        assertEquals(OrgEnroll.SIGNATURE_LEN, signature.size)
        assertTrue(OrgEnroll.verify(pub32, signature))

        // Tampered signature / wrong key: rejected.
        val tampered = signature.copyOf()
        tampered[0] = (tampered[0] + 1).toByte()
        assertFalse(OrgEnroll.verify(pub32, tampered))
        val otherPub = Ed25519Crypto.publicKeyFromSeed(ByteArray(32) { (0x70 + it).toByte() })
        assertFalse(OrgEnroll.verify(otherPub, signature))
    }

    @Test
    fun bearerIsTheInstallPubkeyInLowercaseHex() {
        val token = OrgEnroll.publicKeyHex(seed32)
        assertEquals(64, token.length)
        assertTrue(token.all { it.isDigit() || it in 'a'..'f' })
        assertEquals(pub32.toLowerHex(), token)
        // Same identity as the LOW-6 anonymous reporting key's src_id: one install, no new secret.
        assertEquals(Ed25519Crypto.orgSrcId(pub32), Ed25519Crypto.orgSrcId(token.hexToBytes()))
    }

    /** The body carries exactly the two frozen keys and nothing else (§5.0). */
    @Test
    fun enrollBodyUsesTheFrozenKeys() {
        assertEquals("/device/v1/enroll", OrgEnroll.PATH_ENROLL)
        assertEquals("install_pubkey", OrgEnroll.KEY_INSTALL_PUBKEY)
        assertEquals("sig", OrgEnroll.KEY_SIG)
    }
}
