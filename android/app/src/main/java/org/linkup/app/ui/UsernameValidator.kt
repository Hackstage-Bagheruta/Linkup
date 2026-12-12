package org.linkup.app.ui

import android.os.Build
import org.linkup.app.protocol.IdentityCodec

enum class UsernameValidationError(val message: String) {
    EMPTY("Enter a name."),
    CONTROL_CHARACTERS("Names can't contain line breaks or other control characters."),
}

sealed interface UsernameValidationResult {
    data class Valid(val value: String) : UsernameValidationResult
    data class Invalid(val error: UsernameValidationError) : UsernameValidationResult
}

/** Validation shared by the first-launch screen and its tests. */
object UsernameValidator {
    const val MAX_BYTES = IdentityCodec.MAX_NAME_BYTES

    fun byteCount(raw: String): Int = raw.trim().toByteArray(Charsets.UTF_8).size

    fun validate(raw: String): UsernameValidationResult {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return UsernameValidationResult.Invalid(UsernameValidationError.EMPTY)
        if (containsControlCharacters(trimmed)) {
            return UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS)
        }
        // Truncate only on code-point boundaries, as the IDENTITY and QR encoders do.
        val bounded = IdentityCodec.truncateUtf8AtCodePoint(trimmed, MAX_BYTES).trim()
        if (bounded.isEmpty()) return UsernameValidationResult.Invalid(UsernameValidationError.EMPTY)
        return UsernameValidationResult.Valid(bounded)
    }

    private fun containsControlCharacters(value: String): Boolean {
        var index = 0
        while (index < value.length) {
            val codePoint = value.codePointAt(index)
            when (Character.getType(codePoint)) {
                Character.CONTROL.toInt(),
                Character.LINE_SEPARATOR.toInt(),
                Character.PARAGRAPH_SEPARATOR.toInt() -> return true
            }
            index += Character.charCount(codePoint)
        }
        return false
    }
}

/** Migration policy for silently assigned names from older Android builds. */
object UsernameOnboardingPolicy {
    private val legacyFallbackNames = setOf("FestivalGoer", "LinkUp")

    fun shouldShowOnboarding(
        usernameChosen: Boolean,
        savedName: String?,
        deviceName: String = Build.MODEL ?: "Android",
    ): Boolean {
        if (usernameChosen) return false
        val name = savedName?.trim().orEmpty()
        if (name.isEmpty() || name in legacyFallbackNames) return true
        val oldDeviceDefault = IdentityCodec.truncateUtf8AtCodePoint(deviceName.ifBlank { "Android" })
        return name == oldDeviceDefault
    }
}
