package org.linkup.app.protocol

import java.io.File

/**
 * Persistence contract for RelayEngine's §6.1 seen-message deduplication set.
 * Entries map 8-byte msg_id -> expiry Unix timestamp in seconds (created_at + ttl_sec + 300).
 */
interface SeenSetPersistence {
    fun load(nowSec: Long): Map<Bytes8, Long>
    fun save(entries: Map<Bytes8, Long>)
}

/**
 * Crash-safe, bounded file-backed persistence for the §6.1 dedup seen set (max 4096 entries).
 * Format: one UTF-8 line per entry `<16-char lowercase hex msg_id>:<expiryUnixSec>`.
 * Uses atomic temp-file write + replace so abrupt app kills never corrupt the seen set.
 */
class FileSeenSetStore(
    private val file: File,
    private val maxEntries: Int = BleSpec.SEEN_SET_CAP,
) : SeenSetPersistence {

    @Synchronized
    override fun load(nowSec: Long): Map<Bytes8, Long> {
        if (!file.exists()) return emptyMap()
        val loaded = LinkedHashMap<Bytes8, Long>()
        runCatching {
            file.forEachLine(Charsets.UTF_8) { rawLine ->
                val line = rawLine.trim()
                if (line.isEmpty() || line.startsWith("#")) return@forEachLine
                val sep = line.indexOf(':')
                if (sep != 16) return@forEachLine
                val hex = line.substring(0, sep)
                val expiry = line.substring(sep + 1).toLongOrNull() ?: return@forEachLine
                if (nowSec > expiry) return@forEachLine
                val id = runCatching { Bytes8.fromHex(hex) }.getOrNull() ?: return@forEachLine
                val prev = loaded[id]
                if (prev == null || expiry > prev) {
                    loaded[id] = expiry
                }
            }
        }
        if (loaded.size <= maxEntries) return loaded
        // Enforce cap by keeping entries with the latest expiries (evict earliest-expiring first per §6.1)
        val kept = loaded.entries
            .sortedByDescending { it.value }
            .take(maxEntries)
        val bounded = LinkedHashMap<Bytes8, Long>(kept.size)
        for ((k, v) in kept) {
            bounded[k] = v
        }
        return bounded
    }

    @Synchronized
    override fun save(entries: Map<Bytes8, Long>) {
        runCatching {
            file.parentFile?.mkdirs()
            val bounded = if (entries.size <= maxEntries) {
                entries.entries
            } else {
                entries.entries.sortedByDescending { it.value }.take(maxEntries)
            }
            val sb = StringBuilder(bounded.size * 28)
            for ((id, expiry) in bounded) {
                sb.append(id.toHex()).append(':').append(expiry).append('\n')
            }
            val tmp = File(file.parentFile, "${file.name}.tmp")
            tmp.writeText(sb.toString(), Charsets.UTF_8)
            if (!tmp.renameTo(file)) {
                // Windows fallback when destination exists
                file.writeText(sb.toString(), Charsets.UTF_8)
                tmp.delete()
            }
        }
    }
}
