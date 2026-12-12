package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8

/**
 * AUDIT-3 (f1759522) Android unit tests for [QrPairingGuard]: own-QR rejection, v1/keyless
 * rejection with the exact user-facing messages, v2 acceptance, invalid ids, precedence, and the
 * debug-only v1 QR option.
 */
class QrPairingGuardTest {

    private val own = Bytes8.fromHex("0102030405060708")
    private val friend = Bytes8.fromHex("1112131415161718")

    @Test
    fun scanningOwnQrIsSelfWithExactMessage() {
        assertEquals(QrAdmission.SELF, QrPairingGuard.admit(own, own, isV2 = true, hasLocationKeys = true))
        assertEquals("That's your own LinkUp QR code", QrAdmission.SELF.message)
    }

    @Test
    fun v1QrIsLegacyWithExactMessage() {
        assertEquals(
            QrAdmission.LEGACY_V1,
            QrPairingGuard.admit(friend, own, isV2 = false, hasLocationKeys = null),
        )
        assertEquals("Ask your friend to update LinkUp", QrAdmission.LEGACY_V1.message)
    }

    @Test
    fun keylessV2QrIsLegacy() {
        assertEquals(
            QrAdmission.LEGACY_V1,
            QrPairingGuard.admit(friend, own, isV2 = true, hasLocationKeys = false),
        )
    }

    @Test
    fun v2QrWithLocationKeysIsOk() {
        assertEquals(
            QrAdmission.OK,
            QrPairingGuard.admit(friend, own, isV2 = true, hasLocationKeys = true),
        )
        // A v2 payload that does not report key presence is not treated as keyless.
        assertEquals(
            QrAdmission.OK,
            QrPairingGuard.admit(friend, own, isV2 = true, hasLocationKeys = null),
        )
    }

    @Test
    fun zeroOrInvalidIdIsInvalid() {
        val zero = Bytes8.fromHex("0000000000000000")
        val broadcast = Bytes8.fromHex("ffffffffffffffff")
        assertEquals(
            QrAdmission.INVALID,
            QrPairingGuard.admit(zero, own, isV2 = true, hasLocationKeys = true),
        )
        assertEquals(
            QrAdmission.INVALID,
            QrPairingGuard.admit(broadcast, own, isV2 = true, hasLocationKeys = true),
        )
    }

    @Test
    fun selfWinsOverV1AndKeyless() {
        assertEquals(
            QrAdmission.SELF,
            QrPairingGuard.admit(own, own, isV2 = false, hasLocationKeys = null),
        )
        assertEquals(
            QrAdmission.SELF,
            QrPairingGuard.admit(own, own, isV2 = true, hasLocationKeys = false),
        )
        assertEquals("That's your own LinkUp QR code", QrAdmission.SELF.message)
    }

    @Test
    fun legacyV1QrOptionIsDebugOnly() {
        assertFalse(QrPairingGuard.showLegacyV1QrOption(isDebug = false))
        assertTrue(QrPairingGuard.showLegacyV1QrOption(isDebug = true))
    }
}
