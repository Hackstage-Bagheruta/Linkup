package org.linkup.app.ble

import android.content.Context
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.Ed25519Crypto
import org.linkup.app.protocol.ReportConstants
import org.linkup.app.protocol.hexToBytes
import org.linkup.app.protocol.toLowerHex
import java.security.SecureRandom
import kotlin.math.abs

/**
 * LOW-6 §5 per-install anonymous Ed25519 key store + persisted prompt/rate-limit memory.
 * Completely separate from `user_id`, display name, and organizer keys.
 */
class AnonymousReportKeyStore(context: Context) {
    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val rng = SecureRandom()

    @Synchronized
    fun getOrCreateSeed32(): ByteArray {
        val hex = prefs.getString(KEY_SEED_HEX, null)
        if (hex != null && hex.length == 64) {
            val bytes = runCatching { hex.hexToBytes() }.getOrNull()
            if (bytes != null && bytes.size == 32) {
                val pk = Ed25519Crypto.publicKeyFromSeed(bytes)
                if (Ed25519Crypto.orgSrcId(pk).isValidUserId()) return bytes
            }
        }
        val seed = ByteArray(32)
        while (true) {
            rng.nextBytes(seed)
            val pk = Ed25519Crypto.publicKeyFromSeed(seed)
            if (Ed25519Crypto.orgSrcId(pk).isValidUserId()) break
        }
        prefs.edit().putString(KEY_SEED_HEX, seed.toLowerHex()).apply()
        return seed
    }

    @Synchronized
    fun anonymousSrcId(): Bytes8 =
        Ed25519Crypto.orgSrcId(Ed25519Crypto.publicKeyFromSeed(getOrCreateSeed32()))

    @Synchronized
    fun anonymousSrcIdHex(): String = anonymousSrcId().toHex()

    @Synchronized
    fun ownReportTimes(nowSec: Long = System.currentTimeMillis() / 1000L): List<Long> {
        val raw = prefs.getString(KEY_OWN_TIMES, "").orEmpty()
        if (raw.isBlank()) return emptyList()
        val parsed = raw.split(',').mapNotNull { it.trim().toLongOrNull() }
        val fresh = parsed.filter { abs(nowSec - it) < ReportConstants.RATE_LIMIT_WINDOW_SEC * 2 }
        if (fresh.size != parsed.size) {
            prefs.edit().putString(KEY_OWN_TIMES, fresh.joinToString(",")).apply()
        }
        return fresh
    }

    @Synchronized
    fun recordOwnReportTime(createdAtSec: Long) {
        val updated = ownReportTimes(createdAtSec) + createdAtSec
        prefs.edit().putString(KEY_OWN_TIMES, updated.joinToString(",")).apply()
    }

    @Synchronized
    fun isPrompted(reportIdHex: String, nowSec: Long = System.currentTimeMillis() / 1000L): Boolean {
        val map = loadPromptedMap(nowSec)
        return map.containsKey(reportIdHex)
    }

    @Synchronized
    fun markPrompted(reportIdHex: String, expiresAtSec: Long, nowSec: Long = System.currentTimeMillis() / 1000L) {
        val map = loadPromptedMap(nowSec)
        map[reportIdHex] = expiresAtSec
        savePromptedMap(map)
    }

    private fun loadPromptedMap(nowSec: Long): LinkedHashMap<String, Long> {
        val raw = prefs.getString(KEY_PROMPTED, "").orEmpty()
        val map = LinkedHashMap<String, Long>()
        var pruned = false
        if (raw.isNotBlank()) {
            for (entry in raw.split(';')) {
                val parts = entry.split('=')
                if (parts.size == 2) {
                    val id = parts[0].trim()
                    val exp = parts[1].trim().toLongOrNull() ?: continue
                    if (exp > nowSec) {
                        map[id] = exp
                    } else {
                        pruned = true
                    }
                }
            }
        }
        if (pruned) savePromptedMap(map)
        return map
    }

    private fun savePromptedMap(map: Map<String, Long>) {
        val encoded = map.entries.joinToString(";") { "${it.key}=${it.value}" }
        prefs.edit().putString(KEY_PROMPTED, encoded).apply()
    }

    companion object {
        private const val PREFS_NAME = "linkup_report_key"
        private const val KEY_SEED_HEX = "anon_seed_hex_v1"
        private const val KEY_OWN_TIMES = "own_report_times_v1"
        private const val KEY_PROMPTED = "prompted_reports_v1"
    }
}
