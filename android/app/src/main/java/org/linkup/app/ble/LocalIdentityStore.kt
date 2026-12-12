package org.linkup.app.ble

import android.content.Context
import android.os.Build
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.IdentityCodec
import org.linkup.app.protocol.V13Crypto
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex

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

    /** §7.3: Persistent device Ed25519 identity seed (32 bytes) for FRIEND_REQ/ACK/CONFIRM signing. */
    @Synchronized
    fun getOrCreateEd25519Seed(): ByteArray {
        val stored = prefs.getString(KEY_ED25519_SEED, null)
        if (stored != null && stored.length == 64) {
            runCatching { stored.hexToBytes() }.getOrNull()?.let { if (it.size == 32) return it }
        }
        val fresh = V13Crypto.generateEd25519Seed()
        prefs.edit().putString(KEY_ED25519_SEED, fresh.toLowerHex()).apply()
        return fresh
    }

    /** §7.3: Persistent device X25519 private key (32 bytes) for pairwise LOC AEAD. */
    @Synchronized
    fun getOrCreateX25519PrivateKey(): ByteArray {
        val stored = prefs.getString(KEY_X25519_PRIV, null)
        if (stored != null && stored.length == 64) {
            runCatching { stored.hexToBytes() }.getOrNull()?.let { if (it.size == 32) return it }
        }
        val fresh = V13Crypto.generateX25519PrivateKey()
        prefs.edit().putString(KEY_X25519_PRIV, fresh.toLowerHex()).apply()
        return fresh
    }

    companion object {
        private const val KEY_USER_ID = "user_id_hex"
        private const val KEY_DISPLAY_NAME = "display_name"
        private const val KEY_ED25519_SEED = "ed25519_seed_hex"
        private const val KEY_X25519_PRIV = "x25519_priv_hex"
    }
}
