package org.linkup.app.protocol

/**
 * Reasons a user-entered username cannot be used as the display name (LOW-8 / a8b44212).
 */
enum class UsernameValidationError(val message: String) {
    EMPTY("Enter a name."),
    CONTROL_CHARACTERS("Names can't contain line breaks or other control characters."),
}

sealed class UsernameValidationResult {
    data class Valid(val value: String) : UsernameValidationResult()
    data class Invalid(val error: UsernameValidationError) : UsernameValidationResult()
}

/**
 * Pure validation for the user-chosen display name carried in IDENTITY / pairing QR (SPEC §2: 1–32 bytes UTF-8).
 * Exact parity with iOS `UsernameValidator.swift`:
 * trim whitespace/newlines, reject empty, reject control characters, and truncate to at most
 * 32 UTF-8 bytes on a code-point boundary via [IdentityCodec.truncateUtf8AtCodePoint].
 */
object UsernameValidator {
    const val MAX_BYTES: Int = IdentityCodec.MAX_NAME_BYTES

    /** Number of UTF-8 bytes [raw] occupies after trimming whitespace/newlines (before truncation). */
    fun byteCount(raw: String): Int =
        trimWhitespaceAndNewlines(raw).toByteArray(Charsets.UTF_8).size

    /**
     * Trims leading/trailing whitespace and line breaks without stripping ASCII control codes
     * like `\u0007` or `\u0000` (matching Swift's `.whitespacesAndNewlines`).
     */
    fun trimWhitespaceAndNewlines(value: String): String {
        if (value.isEmpty()) return ""
        var start = 0
        while (start < value.length) {
            val cp = value.codePointAt(start)
            if (!isWhitespaceOrNewline(cp)) break
            start += Character.charCount(cp)
        }
        var end = value.length
        while (end > start) {
            val cp = value.codePointBefore(end)
            if (!isWhitespaceOrNewline(cp)) break
            end -= Character.charCount(cp)
        }
        return value.substring(start, end)
    }

    fun containsControlCharacters(value: String): Boolean {
        var i = 0
        while (i < value.length) {
            val cp = value.codePointAt(i)
            val type = Character.getType(cp)
            if (type == Character.CONTROL.toInt() ||
                type == Character.LINE_SEPARATOR.toInt() ||
                type == Character.PARAGRAPH_SEPARATOR.toInt()
            ) {
                return true
            }
            i += Character.charCount(cp)
        }
        return false
    }

    /** Returns the sanitized, wire-safe name, or the reason it was rejected. */
    fun validate(raw: String): UsernameValidationResult {
        val trimmed = trimWhitespaceAndNewlines(raw)
        if (trimmed.isEmpty()) return UsernameValidationResult.Invalid(UsernameValidationError.EMPTY)
        if (containsControlCharacters(trimmed)) {
            return UsernameValidationResult.Invalid(UsernameValidationError.CONTROL_CHARACTERS)
        }
        val bounded = trimWhitespaceAndNewlines(IdentityCodec.truncateUtf8AtCodePoint(trimmed, MAX_BYTES))
        if (bounded.isEmpty()) return UsernameValidationResult.Invalid(UsernameValidationError.EMPTY)
        return UsernameValidationResult.Valid(bounded)
    }

    private fun isWhitespaceOrNewline(cp: Int): Boolean =
        cp == 0x09 || // TAB
            cp == 0x0A || // LF
            cp == 0x0B || // VT
            cp == 0x0C || // FF
            cp == 0x0D || // CR
            cp == 0x20 || // SPACE
            cp == 0x85 || // NEL
            cp == 0xA0 || // NBSP
            cp == 0x2028 || // LINE SEPARATOR
            cp == 0x2029 || // PARAGRAPH SEPARATOR
            Character.getType(cp) == Character.SPACE_SEPARATOR.toInt()
}

/**
 * Decides whether the first-launch "Choose a username" screen must be shown (LOW-8 / a8b44212).
 * Exact parity with iOS `UsernameOnboardingPolicy`:
 * - Once [usernameChosen] is true, onboarding never shows again.
 * - Fresh installs (`savedName` null/blank) and legacy silent defaults (`FestivalGoer`, `Android`,
 *   `LinkUp`, or truncated `Build.MODEL`) see onboarding once.
 * - Existing users who already saved a custom name skip onboarding and migrate silently.
 */
object UsernameOnboardingPolicy {
    const val LEGACY_FALLBACK_NAME = "FestivalGoer"
    private val SILENT_FALLBACK_NAMES = setOf(LEGACY_FALLBACK_NAME, "Android", "LinkUp")

    fun shouldShowOnboarding(
        usernameChosen: Boolean,
        savedName: String?,
        deviceModel: String,
    ): Boolean {
        if (usernameChosen) return false
        val trimmed = savedName?.let { UsernameValidator.trimWhitespaceAndNewlines(it) } ?: return true
        if (trimmed.isEmpty()) return true
        if (trimmed in SILENT_FALLBACK_NAMES) return true
        val silentDeviceDefault = IdentityCodec.truncateUtf8AtCodePoint(
            UsernameValidator.trimWhitespaceAndNewlines(deviceModel),
            IdentityCodec.MAX_NAME_BYTES,
        )
        if (silentDeviceDefault.isNotEmpty() && trimmed == silentDeviceDefault) return true
        return false
    }
}
