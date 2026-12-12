package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import java.io.File
import java.util.Base64

/**
 * Local message history store (in-memory + optional atomic file persistence).
 *
 * Strictly decoupled from [PeerSessionRegistry] (friendships/keys) and
 * [org.linkup.app.protocol.FileSeenSetStore] (§6.1 dedup set): deleting a conversation
 * clears ONLY local message history and interaction-sort state for that peer so
 * friendships remain intact and previously seen `msg_id`s are never re-delivered.
 */
class ConversationHistoryStore(
    private val file: File? = null,
) {
    private val messages = ArrayList<DeliveredMessageItem>()
    private val lastInteractionSequence = HashMap<Bytes8, Long>()
    private var nextInteractionSequence = 0L

    init {
        loadFromDisk()
    }

    @Synchronized
    fun addMessage(item: DeliveredMessageItem) {
        messages.add(item)
        item.peerUserId?.let { peerId ->
            nextInteractionSequence += 1L
            lastInteractionSequence[peerId] = nextInteractionSequence
        }
        persistToDisk()
    }

    @Synchronized
    fun markDelivered(ackedMsgId: Bytes8, trace: String): Boolean {
        val target = messages.firstOrNull { it.msgId == ackedMsgId } ?: return false
        target.deliveredTrace = trace
        persistToDisk()
        return true
    }

    /**
     * Deletes all local messages for [peerUserId] (both in-memory and on disk) and clears
     * its last-interaction sequence so the peer drops below active conversations.
     * Does NOT touch friendships or the BLE relay dedup set.
     */
    @Synchronized
    fun deleteConversation(peerUserId: Bytes8, friendName: String = ""): Int {
        val peerShort = peerUserId.shortHex()
        val before = messages.size
        messages.removeAll { m ->
            val explicitPeer = m.peerUserId
            if (explicitPeer != null) {
                explicitPeer == peerUserId
            } else {
                (friendName.isNotBlank() && m.hopTraceDisplay.contains(friendName, ignoreCase = true)) ||
                    m.hopTraceDisplay.contains(peerShort, ignoreCase = true)
            }
        }
        lastInteractionSequence.remove(peerUserId)
        val removed = before - messages.size
        persistToDisk()
        return removed
    }

    /**
     * Deletes all local message histories across every conversation (in-memory and on disk).
     * Paired friends and the BLE relay dedup set remain untouched.
     */
    @Synchronized
    fun deleteAllConversations(): Int {
        val removed = messages.size
        messages.clear()
        lastInteractionSequence.clear()
        persistToDisk()
        return removed
    }

    @Synchronized
    fun snapshot(): List<DeliveredMessageItem> = messages.map { it.copy() }

    @Synchronized
    fun interactionSequences(): Map<Bytes8, Long> = HashMap(lastInteractionSequence)

    @Synchronized
    fun messagesForPeer(peerUserId: Bytes8, friendName: String): List<DeliveredMessageItem> =
        ConversationSorter.messagesForPeer(peerUserId, friendName, messages.map { it.copy() })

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
                if (parts.size < 7) continue
                val msgId = runCatching { Bytes8.fromHex(parts[0]) }.getOrNull() ?: continue
                val peerId = if (parts[1].isEmpty()) null else runCatching { Bytes8.fromHex(parts[1]) }.getOrNull()
                val tsMs = parts[2].toLongOrNull() ?: continue
                val isOutgoing = parts[3] == "1"
                val hopTrace = runCatching { String(dec.decode(parts[4]), Charsets.UTF_8) }.getOrNull() ?: continue
                val text = runCatching { String(dec.decode(parts[5]), Charsets.UTF_8) }.getOrNull() ?: continue
                val deliveredTrace = if (parts[6].isEmpty()) {
                    null
                } else {
                    runCatching { String(dec.decode(parts[6]), Charsets.UTF_8) }.getOrNull()
                }
                messages.add(
                    DeliveredMessageItem(
                        msgId = msgId,
                        text = text,
                        hopTraceDisplay = hopTrace,
                        timestampMs = tsMs,
                        isOutgoing = isOutgoing,
                        deliveredTrace = deliveredTrace,
                        peerUserId = peerId,
                    ),
                )
                if (peerId != null) {
                    nextInteractionSequence += 1L
                    lastInteractionSequence[peerId] = nextInteractionSequence
                }
            }
        } catch (_: Exception) {
            // Corrupt file is ignored cleanly so the app never crashes on boot.
            messages.clear()
            lastInteractionSequence.clear()
            nextInteractionSequence = 0L
        }
    }

    private fun persistToDisk() {
        val f = file ?: return
        try {
            f.parentFile?.mkdirs()
            val enc = Base64.getEncoder()
            val sb = StringBuilder()
            sb.append(FORMAT_HEADER).append('\n')
            for (m in messages) {
                sb.append(m.msgId.toHex()).append('|')
                    .append(m.peerUserId?.toHex() ?: "").append('|')
                    .append(m.timestampMs).append('|')
                    .append(if (m.isOutgoing) '1' else '0').append('|')
                    .append(enc.encodeToString(m.hopTraceDisplay.toByteArray(Charsets.UTF_8))).append('|')
                    .append(enc.encodeToString(m.text.toByteArray(Charsets.UTF_8))).append('|')
                    .append(m.deliveredTrace?.let { enc.encodeToString(it.toByteArray(Charsets.UTF_8)) } ?: "")
                    .append('\n')
            }
            val tmp = File(f.parentFile, "${f.name}.tmp")
            tmp.writeText(sb.toString(), Charsets.UTF_8)
            if (!tmp.renameTo(f)) {
                tmp.copyTo(f, overwrite = true)
                tmp.delete()
            }
        } catch (_: Exception) {
            // Best-effort persistence; never crash BLE/UI thread.
        }
    }

    companion object {
        private const val FORMAT_HEADER = "LINKUP_MSG_V1"
    }
}
