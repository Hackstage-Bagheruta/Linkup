package org.linkup.app.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.FirstRunSequencer
import org.linkup.app.ble.FirstRunStep

/**
 * LOW-8 (a8b44212) Android unit tests — exact parity with iOS `UsernameOnboardingTests.swift`.
 */
class UsernameOnboardingTest {

    @Test
    fun emptyAndWhitespaceAreRejected() {
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.EMPTY),
            UsernameValidator.validate(""),
        )
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.EMPTY),
            UsernameValidator.validate("   \n\t  "),
        )
    }

    @Test
    fun surroundingWhitespaceIsTrimmedAndInteriorSpacesKept() {
        assertEquals(UsernameValidationResult.Valid("Ana"), UsernameValidator.validate("  Ana \n"))
        assertEquals(UsernameValidationResult.Valid("Ana Maria"), UsernameValidator.validate("Ana Maria"))
    }

    @Test
    fun controlCharactersAreRejected() {
        val invalid = listOf(
            "Ana\nMaria",
            "Ana\u0007",
            "A\u0000B",
            "A\u007FB",
            "A\u2028B",
        )
        for (sample in invalid) {
            assertEquals(
                "Expected control character rejection for '$sample'",
                UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS),
                UsernameValidator.validate(sample),
            )
        }
    }

    @Test
    fun exact32AndLongAsciiTruncatedCleanly() {
        val exact = "a".repeat(32)
        assertEquals(UsernameValidationResult.Valid(exact), UsernameValidator.validate(exact))

        val long = "b".repeat(40)
        assertEquals(UsernameValidationResult.Valid("b".repeat(32)), UsernameValidator.validate(long))
    }

    @Test
    fun multibyteTruncationStopsAtCodePointBoundary() {
        // "ă" is 2 bytes in UTF-8; 17 -> 16 (32 bytes).
        val romanian = "\u0103".repeat(17)
        val resRo = UsernameValidator.validate(romanian) as UsernameValidationResult.Valid
        assertEquals("\u0103".repeat(16), resRo.value)
        assertEquals(32, resRo.value.toByteArray(Charsets.UTF_8).size)

        // 3-byte CJK "音": 11 * 3 = 33 bytes -> 10 fit (30 bytes).
        val cjk = "\u97F3".repeat(11)
        val resCjk = UsernameValidator.validate(cjk) as UsernameValidationResult.Valid
        assertEquals("\u97F3".repeat(10), resCjk.value)
        assertEquals(30, resCjk.value.toByteArray(Charsets.UTF_8).size)
    }

    @Test
    fun emojiAcceptedAndTruncatedOnScalarBoundaryAndZwjAllowed() {
        assertEquals(UsernameValidationResult.Valid("Rares \uD83C\uDF89"), UsernameValidator.validate("Rares \uD83C\uDF89"))

        // "🎶" is 4 UTF-8 bytes; "abc" + 8 * 4 = 35 bytes -> "abc" + 7 * 4 = 31 bytes.
        val notes = "abc" + "\uD83C\uDFB6".repeat(8)
        val res = UsernameValidator.validate(notes) as UsernameValidationResult.Valid
        assertEquals("abc" + "\uD83C\uDFB6".repeat(7), res.value)
        assertEquals(31, res.value.toByteArray(Charsets.UTF_8).size)

        // Family ZWJ emoji uses U+200D (FORMAT, not CONTROL) and must be accepted.
        val family = "\uD83D\uDC68\u200D\uD83D\uDC69\u200D\uD83D\uDC67"
        assertEquals(UsernameValidationResult.Valid(family), UsernameValidator.validate(family))
    }

    @Test
    fun truncationDoesNotLeaveTrailingWhitespace() {
        val raw = "x".repeat(31) + " yz"
        val res = UsernameValidator.validate(raw) as UsernameValidationResult.Valid
        assertEquals("x".repeat(31), res.value)
    }

    @Test
    fun validatedNameEncodesIntoIdentityAndQrCleanly() {
        val userId = Bytes8.fromHex("a1a1a1a1a1a1a1a1")
        val res = UsernameValidator.validate("\uD83C\uDFB6".repeat(20)) as UsernameValidationResult.Valid
        val encoded = IdentityCodec.encode(userId, res.value)
        val decoded = IdentityCodec.decode(encoded)
        assertEquals(res.value, decoded?.displayName)

        val uri = QrPayloadCodec.encodeFriendPair(userId, res.value)
        val parsed = QrPayloadCodec.parse(uri) as QrParseResult.Ok
        assertEquals(res.value, (parsed.payload as QrPayload.FriendPair).displayName)
    }

    @Test
    fun byteCountReflectsTrimmedInput() {
        assertEquals(2, UsernameValidator.byteCount("  ab  "))
        assertEquals(4, UsernameValidator.byteCount("\uD83C\uDFB6"))
    }

    @Test
    fun onboardingPolicyShownOnceAndMigratesRealNames() {
        val device = "SM-A366B"
        // Fresh install -> shown
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, null, device))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "", device))
        // Legacy fallbacks -> shown
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "FestivalGoer", device))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "Android", device))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "LinkUp", device))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, device, device))
        val longModel = "D".repeat(40)
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "D".repeat(32), longModel))

        // Existing user who already chose a real name -> skipped
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(false, "Rares", device))

        // Once flag is set -> never shown again even if name matches fallback
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(true, null, device))
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(true, "FestivalGoer", device))
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(true, device, device))
    }

    @Test
    fun firstRunSequencerBlocksBluetoothUntilUsernameChosen() {
        // P1 11a6cd45: the first run is username -> one Bluetooth explainer -> done. Optional permissions
        // (notifications / camera / map location) are requested just in time, never here.
        assertEquals(
            FirstRunStep.USERNAME,
            FirstRunSequencer.nextStep(
                hasUsername = false,
                hasBluetoothPermissions = false,
                bluetoothRequestedThisSession = false,
            ),
        )
        assertEquals(
            FirstRunStep.BLUETOOTH,
            FirstRunSequencer.nextStep(
                hasUsername = true,
                hasBluetoothPermissions = false,
                bluetoothRequestedThisSession = false,
            ),
        )
        assertEquals(
            FirstRunStep.DONE,
            FirstRunSequencer.nextStep(
                hasUsername = true,
                hasBluetoothPermissions = true,
                bluetoothRequestedThisSession = false,
            ),
        )
    }
}
