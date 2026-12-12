package org.linkup.app.ble

import android.content.Context
import android.os.Build
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.IdentityCodec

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
    fun getDisplayName(): String {
        val stored = prefs.getString(KEY_DISPLAY_NAME, null)
        if (!stored.isNullOrBlank()) return IdentityCodec.truncateUtf8AtCodePoint(stored)
        val fallback = IdentityCodec.truncateUtf8AtCodePoint(
            (Build.MODEL ?: "Android").ifBlank { "Android" },
            IdentityCodec.MAX_NAME_BYTES,
        )
        prefs.edit().putString(KEY_DISPLAY_NAME, fallback).apply()
        return fallback
    }

    @Synchronized
    fun setDisplayName(name: String): String {
        val clean = IdentityCodec.truncateUtf8AtCodePoint(name.trim()).ifBlank { "LinkUp" }
        prefs.edit().putString(KEY_DISPLAY_NAME, clean).apply()
        return clean
    }

    companion object {
        private const val KEY_USER_ID = "user_id_hex"
        private const val KEY_DISPLAY_NAME = "display_name"
    }
}
