package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import java.io.File
import java.util.Base64

/**
 * Persisted record for a paired LinkUp friend (LOW-3 edc5db89).
 *
 * Holds the friend's stable [userId], display name, pairing timestamp, and any
 * locally stored pairing key material (cleared together when the friend is removed).
 */
data class PersistedFriendRecord(
    val userId: Bytes8,
    val displayName: String,
    val pairedAtMs: Long,
    val pairingKeyBytes: ByteArray? = null,
    val ed25519Pub: ByteArray? = null,
    val x25519Pub: ByteArray? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PersistedFriendRecord) return false
        return userId == other.userId &&
            displayName == other.displayName &&
            pairedAtMs == other.pairedAtMs &&
            (pairingKeyBytes?.contentEquals(other.pairingKeyBytes) ?: (other.pairingKeyBytes == null)) &&
            (ed25519Pub?.contentEquals(other.ed25519Pub) ?: (other.ed25519Pub == null)) &&
            (x25519Pub?.contentEquals(other.x25519Pub) ?: (other.x25519Pub == null))
    }

    override fun hashCode(): Int {
        var result = userId.hashCode()
        result = 31 * result + displayName.hashCode()
        result = 31 * result + pairedAtMs.hashCode()
        result = 31 * result + (pairingKeyBytes?.contentHashCode() ?: 0)
        result = 31 * result + (ed25519Pub?.contentHashCode() ?: 0)
        result = 31 * result + (x25519Pub?.contentHashCode() ?: 0)
        return result
    }
}

/**
 * Atomic file-persisted store for paired friends and local pairing keys
 * (`files/friends/paired_v1.dat`).
 *
 * Strictly separate from [ConversationHistoryStore] (messages) and
 * [org.linkup.app.protocol.FileSeenSetStore] (§6.1 dedup set) so removing a friend
 * clears ONLY friendship identity + local pairing keys while leaving message deletion
 * optional and keeping the replay/dedup set intact.
 */
class PairedFriendStore(
    private val file: File? = null,
) {
    private val friends = LinkedHashMap<Bytes8, PersistedFriendRecord>()

    init {
        loadFromDisk()
    }

    @Synchronized
    fun upsert(
        userId: Bytes8,
        displayName: String,
        pairedAtMs: Long,
        pairingKeyBytes: ByteArray? = null,
        ed25519Pub: ByteArray? = null,
        x25519Pub: ByteArray? = null,
    ) {
        val existing = friends[userId]
        val effectivePairedAt = existing?.pairedAtMs ?: pairedAtMs
        val effectiveKey = pairingKeyBytes?.copyOf() ?: existing?.pairingKeyBytes?.copyOf()
        val effectiveIk = ed25519Pub?.copyOf() ?: existing?.ed25519Pub?.copyOf()
        val effectiveXpk = x25519Pub?.copyOf() ?: existing?.x25519Pub?.copyOf()
        friends[userId] = PersistedFriendRecord(
            userId = userId,
            displayName = displayName,
            pairedAtMs = effectivePairedAt,
            pairingKeyBytes = effectiveKey,
            ed25519Pub = effectiveIk,
            x25519Pub = effectiveXpk,
        )
        persistToDisk()
    }

    @Synchronized
    fun remove(userId: Bytes8): Boolean {
        val removed = friends.remove(userId) != null
        if (removed) {
            persistToDisk()
        }
        return removed
    }

    @Synchronized
    fun contains(userId: Bytes8): Boolean = friends.containsKey(userId)

    @Synchronized
    fun get(userId: Bytes8): PersistedFriendRecord? = friends[userId]?.let {
        it.copy(
            pairingKeyBytes = it.pairingKeyBytes?.copyOf(),
            ed25519Pub = it.ed25519Pub?.copyOf(),
            x25519Pub = it.x25519Pub?.copyOf(),
        )
    }

    @Synchronized
    fun all(): List<PersistedFriendRecord> = friends.values.map {
        it.copy(
            pairingKeyBytes = it.pairingKeyBytes?.copyOf(),
            ed25519Pub = it.ed25519Pub?.copyOf(),
            x25519Pub = it.x25519Pub?.copyOf(),
        )
    }

    private fun loadFromDisk() {
        val f = file ?: return
        if (!f.exists() || !f.isFile) return
        try {
            val lines = f.readLines(Charsets.UTF_8)
            if (lines.isEmpty() || lines.first().trim() != FORMAT_HEADER) return
            val dec = Base64.getDecoder()
            for (line in lines.drop(1)) {
                if (line.isBlank()) continue
                val parts = line.split('|')
                if (parts.size < 4) continue
                val uid = runCatching { Bytes8.fromHex(parts[0]) }.getOrNull() ?: continue
                val pairedAt = parts[1].toLongOrNull() ?: continue
                val name = runCatching { String(dec.decode(parts[2]), Charsets.UTF_8) }.getOrNull() ?: continue
                val keyBytes = if (parts[3].isEmpty()) {
                    null
                } else {
                    runCatching { dec.decode(parts[3]) }.getOrNull()
                }
                val ikBytes = parts.getOrNull(4)?.takeIf { it.isNotEmpty() }?.let {
                    runCatching { dec.decode(it) }.getOrNull()?.takeIf { b -> b.size == 32 }
                }
                val xpkBytes = parts.getOrNull(5)?.takeIf { it.isNotEmpty() }?.let {
                    runCatching { dec.decode(it) }.getOrNull()?.takeIf { b -> b.size == 32 }
                }
                friends[uid] = PersistedFriendRecord(
                    userId = uid,
                    displayName = name,
                    pairedAtMs = pairedAt,
                    pairingKeyBytes = keyBytes,
                    ed25519Pub = ikBytes,
                    x25519Pub = xpkBytes,
                )
            }
        } catch (_: Exception) {
            friends.clear()
        }
    }

    private fun persistToDisk() {
        val f = file ?: return
        try {
            f.parentFile?.mkdirs()
            val enc = Base64.getEncoder()
            val sb = StringBuilder()
            sb.append(FORMAT_HEADER).append('\n')
            for (rec in friends.values) {
                sb.append(rec.userId.toHex()).append('|')
                    .append(rec.pairedAtMs).append('|')
                    .append(enc.encodeToString(rec.displayName.toByteArray(Charsets.UTF_8))).append('|')
                    .append(rec.pairingKeyBytes?.let { enc.encodeToString(it) } ?: "").append('|')
                    .append(rec.ed25519Pub?.let { enc.encodeToString(it) } ?: "").append('|')
                    .append(rec.x25519Pub?.let { enc.encodeToString(it) } ?: "")
                    .append('\n')
            }
            val tmp = File(f.parentFile, "${f.name}.tmp")
            tmp.writeText(sb.toString(), Charsets.UTF_8)
            if (!tmp.renameTo(f)) {
                tmp.copyTo(f, overwrite = true)
                tmp.delete()
            }
        } catch (_: Exception) {
            // Best-effort persistence; in-memory state stays authoritative.
        }
    }

    companion object {
        private const val FORMAT_HEADER = "LINKUP_FRIENDS_V1"
    }
}

/** Result of removing a paired friend via [FriendDeletionCoordinator.removeFriend]. */
data class FriendRemovalResult(
    val friendRemoved: Boolean,
    val deletedMessagesCount: Int,
)

/**
 * Shared testable coordinator for LOW-3 Android friend deletion (`edc5db89`).
 *
 * Removes the friend's identity and local pairing keys from [PeerSessionRegistry]
 * (and its persisted [PairedFriendStore]), deletes local message history ONLY when
 * [deleteMessages] is true, and never touches the §6.1 relay dedup set.
 */
object FriendDeletionCoordinator {
    fun removeFriend(
        peerRegistry: PeerSessionRegistry,
        conversationStore: ConversationHistoryStore,
        peerUserId: Bytes8,
        deleteMessages: Boolean,
        /**
         * PAIR-ONCE-BROKEN (7a355ed6): releases the pairing state scoped to this peer (the consumed QR
         * token it created, any in-flight request/SAS prompt for it) so the same two phones can pair
         * again without wiping the app. Defaulted so the store stays decoupled from the pairing engine.
         */
        pairingReset: (Bytes8) -> Unit = {},
    ): FriendRemovalResult {
        val friendName = peerRegistry.resolveDisplayName(peerUserId) ?: ""
        val friendRemoved = peerRegistry.removeFriend(peerUserId)
        pairingReset(peerUserId)
        val deletedMsgs = if (deleteMessages) {
            conversationStore.deleteConversation(peerUserId, friendName)
        } else {
            0
        }
        return FriendRemovalResult(
            friendRemoved = friendRemoved,
            deletedMessagesCount = deletedMsgs,
        )
    }
}
