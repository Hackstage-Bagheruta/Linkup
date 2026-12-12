package org.linkup.app.ble

import android.content.Context
import android.os.Build
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.UsernameOnboardingPolicy
import org.linkup.app.protocol.UsernameValidationResult
import org.linkup.app.protocol.UsernameValidator

/**
 * Persists device's CSPRNG 8-byte user_id (§2) and UTF-8 display name across launches.
 */
class LocalIdentityStore(context: Context) {
    private val prefs = context.getSharedPreferences("linkup_identity", Context.MODE_PRIVATE)

    @Synchronized
    fun getOrCreateUserId(): Bytes8 {
        val stored = prefs.getString(KEY_USER_ID, null)
        if (stored != null && stored.length == 16) {
            runCatching { Bytes8.fromHex(stored) }.getOrNull()?.let {
                if (it.isValidUserId()) return it
            }
        }
        val fresh = Bytes8.randomUserId()
        prefs.edit().putString(KEY_USER_ID, fresh.toHex()).apply()
        return fresh
    }

    @Synchronized
    fun rawSavedDisplayName(): String? = prefs.getString(KEY_DISPLAY_NAME, null)

    @Synchronized
    fun isUsernameChosen(): Boolean = prefs.getBoolean(KEY_USERNAME_CHOSEN, false)

    /**
     * LOW-8: returns true if first-launch username onboarding must be shown.
     * Migrates existing users who already saved a real custom name so they never see onboarding.
     */
    @Synchronized
    fun needsUsernameOnboarding(deviceModel: String = Build.MODEL ?: "Android"): Boolean {
        val show = UsernameOnboardingPolicy.shouldShowOnboarding(
            usernameChosen = isUsernameChosen(),
            savedName = rawSavedDisplayName(),
            deviceModel = deviceModel,
        )
        if (!show && !isUsernameChosen()) {
            prefs.edit().putBoolean(KEY_USERNAME_CHOSEN, true).apply()
        }
        return show
    }

    @Synchronized
    fun getDisplayName(): String {
        val stored = prefs.getString(KEY_DISPLAY_NAME, null)
        if (!stored.isNullOrBlank()) return IdentityCodec.truncateUtf8AtCodePoint(stored)
        return IdentityCodec.truncateUtf8AtCodePoint(
            (Build.MODEL ?: "Android").ifBlank { "Android" },
            IdentityCodec.MAX_NAME_BYTES,
        )
    }

    @Synchronized
    fun completeUsernameOnboarding(rawName: String): UsernameValidationResult {
        val result = UsernameValidator.validate(rawName)
        if (result is UsernameValidationResult.Valid) {
            prefs.edit()
                .putString(KEY_DISPLAY_NAME, result.value)
                .putBoolean(KEY_USERNAME_CHOSEN, true)
                .apply()
        }
        return result
    }

    @Synchronized
    fun updateDisplayNameValidated(rawName: String): UsernameValidationResult {
        val result = UsernameValidator.validate(rawName)
        if (result is UsernameValidationResult.Valid) {
            prefs.edit()
                .putString(KEY_DISPLAY_NAME, result.value)
                .putBoolean(KEY_USERNAME_CHOSEN, true)
                .apply()
        }
        return result
    }

    @Synchronized
    fun setDisplayName(name: String): String {
        val res = updateDisplayNameValidated(name)
        return when (res) {
            is UsernameValidationResult.Valid -> res.value
            is UsernameValidationResult.Invalid -> getDisplayName()
        }
    }

    companion object {
        private const val KEY_USER_ID = "user_id_hex"
        private const val KEY_DISPLAY_NAME = "display_name"
        private const val KEY_USERNAME_CHOSEN = "username_chosen"
    }
}
