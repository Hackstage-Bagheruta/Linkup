package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UsernameValidatorTest {
    @Test
    fun rejectsEmptyAndWhitespaceOnlyNames() {
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.EMPTY),
            UsernameValidator.validate(""),
        )
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.EMPTY),
            UsernameValidator.validate("  \n\t  "),
        )
    }

    @Test
    fun trimsWhitespaceAndKeepsInteriorSpaces() {
        assertEquals(UsernameValidationResult.Valid("Ana Maria"), UsernameValidator.validate("  Ana Maria  "))
    }

    @Test
    fun rejectsControlCharactersAndLineSeparators() {
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS),
            UsernameValidator.validate("Ana\nMaria"),
        )
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS),
            UsernameValidator.validate("Ana\u0007"),
        )
        assertEquals(
            UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS),
            UsernameValidator.validate("Ana\u2028Maria"),
        )
    }

    @Test
    fun acceptsExactly32AsciiBytesAndTruncatesLongAscii() {
        val exactly32 = "a".repeat(32)
        assertEquals(UsernameValidationResult.Valid(exactly32), UsernameValidator.validate(exactly32))
        assertEquals(UsernameValidationResult.Valid("b".repeat(32)), UsernameValidator.validate("b".repeat(40)))
    }

    @Test
    fun truncatesMultibyteNamesAtCodePointBoundaries() {
        val twoByteName = "ă".repeat(17)
        val twoByteResult = UsernameValidator.validate(twoByteName) as UsernameValidationResult.Valid
        assertEquals("ă".repeat(16), twoByteResult.value)
        assertEquals(32, twoByteResult.value.toByteArray(Charsets.UTF_8).size)

        val fourByteName = "🎶".repeat(9)
        val fourByteResult = UsernameValidator.validate(fourByteName) as UsernameValidationResult.Valid
        assertEquals("🎶".repeat(8), fourByteResult.value)
        assertEquals(32, fourByteResult.value.toByteArray(Charsets.UTF_8).size)
    }

    @Test
    fun trimsAgainAfterTruncation() {
        val input = "x".repeat(31) + " yz"
        assertEquals(UsernameValidationResult.Valid("x".repeat(31)), UsernameValidator.validate(input))
    }

    @Test
    fun counterCountsTrimmedUtf8Bytes() {
        assertEquals(2, UsernameValidator.byteCount("  ab  "))
        assertEquals(4, UsernameValidator.byteCount("🎶"))
    }
}

class UsernameOnboardingPolicyTest {
    @Test
    fun freshInstallAndLegacyFallbackNamesShowOnboarding() {
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, null, "Pixel"))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "FestivalGoer", "Pixel"))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "LinkUp", "Pixel"))
        assertTrue(UsernameOnboardingPolicy.shouldShowOnboarding(false, "Pixel", "Pixel"))
    }

    @Test
    fun savedRealNameIsMigratedAndSkipsOnboarding() {
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(false, "Ana", "Pixel"))
    }

    @Test
    fun chosenFlagPreventsRepeatingOnboarding() {
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(true, null, "Pixel"))
        assertFalse(UsernameOnboardingPolicy.shouldShowOnboarding(true, "FestivalGoer", "Pixel"))
    }
}
