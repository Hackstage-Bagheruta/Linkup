package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8

/**
 * Pure deterministic sorter for the Messages conversation list — exact parity with iOS
 * `AppState.sortPairedFriends` (fix/ios-sort-conversations @ f698126):
 * 1. Latest sent/received message `timestampMs` descending (friends with messages always precede those without).
 * 2. Monotonic `interactionSequenceByPeerId` descending (tie-breaks same-millisecond messages).
 * 3. `pairedAtMs` descending, then `displayName` ascending (case-insensitive), then `userId.toHex()` ascending.
 */
data class PartitionedConversationList(
    val conversationRows: List<PairedFriendRecord>,
    val friendsWithoutMessages: List<PairedFriendRecord>,
)

/** F-02: one row per unpaired inbound sender (read-only; MSG is only composed to paired friends). */
data class UnknownSender(
    val peerUserId: Bytes8,
    val lastText: String,
    val lastTimestampMs: Long,
)

object ConversationSorter {

    /**
     * BUG bed618ec: Splits paired friends into:
     * - [PartitionedConversationList.conversationRows]: ONLY friends with >= 1 message (sorted by latest interaction).
     * - [PartitionedConversationList.friendsWithoutMessages]: remaining paired friends (shown under "Friends").
     */
    /** F-02: inbound messages whose sender is not a paired friend (and not us), one row per sender. */
    fun unknownSenders(
        messages: List<DeliveredMessageItem>,
        pairedIds: Set<Bytes8>,
        ownId: Bytes8,
    ): List<UnknownSender> {
        val latest = HashMap<Bytes8, DeliveredMessageItem>()
        for (message in messages) {
            if (message.isOutgoing) continue
            val peer = message.peerUserId ?: continue
            if (peer == ownId || peer in pairedIds) continue
            val current = latest[peer]
            if (current == null || message.timestampMs > current.timestampMs) {
                latest[peer] = message
            }
        }
        return latest.values
            .sortedByDescending { it.timestampMs }
            .mapNotNull { m ->
                val peer = m.peerUserId ?: return@mapNotNull null
                UnknownSender(peerUserId = peer, lastText = m.text, lastTimestampMs = m.timestampMs)
            }
    }

    fun partitionConversationsAndFriends(
        friends: List<PairedFriendRecord>,
        messages: List<DeliveredMessageItem>,
        interactionSequenceByPeerId: Map<Bytes8, Long> = emptyMap(),
    ): PartitionedConversationList {
        val sorted = sortPairedFriends(friends, messages, interactionSequenceByPeerId)
        val withMsgs = ArrayList<PairedFriendRecord>()
        val withoutMsgs = ArrayList<PairedFriendRecord>()
        for (friend in sorted) {
            if (messagesForPeer(friend.userId, friend.displayName, messages).isNotEmpty()) {
                withMsgs.add(friend)
            } else {
                withoutMsgs.add(friend)
            }
        }
        return PartitionedConversationList(
            conversationRows = withMsgs,
            friendsWithoutMessages = withoutMsgs,
        )
    }

    fun sortPairedFriends(
        friends: List<PairedFriendRecord>,
        messages: List<DeliveredMessageItem>,
        interactionSequenceByPeerId: Map<Bytes8, Long> = emptyMap(),
    ): List<PairedFriendRecord> {
        val latestTsByPeer = HashMap<Bytes8, Long>()
        for (msg in messages) {
            val peerId = msg.peerUserId ?: continue
            val existing = latestTsByPeer[peerId]
            if (existing == null || msg.timestampMs > existing) {
                latestTsByPeer[peerId] = msg.timestampMs
            }
        }

        return friends.sortedWith { lhs, rhs ->
            val lhsTs = latestTsByPeer[lhs.userId]
            val rhsTs = latestTsByPeer[rhs.userId]

            when {
                lhsTs != null && rhsTs == null -> return@sortedWith -1
                lhsTs == null && rhsTs != null -> return@sortedWith 1
                lhsTs != null && rhsTs != null -> {
                    if (lhsTs != rhsTs) {
                        return@sortedWith rhsTs.compareTo(lhsTs)
                    }
                    val lSeq = interactionSequenceByPeerId[lhs.userId] ?: 0L
                    val rSeq = interactionSequenceByPeerId[rhs.userId] ?: 0L
                    if (lSeq != rSeq) {
                        return@sortedWith rSeq.compareTo(lSeq)
                    }
                }
            }

            if (lhs.pairedAtMs != rhs.pairedAtMs) {
                return@sortedWith rhs.pairedAtMs.compareTo(lhs.pairedAtMs)
            }
            val nameCmp = lhs.displayName.compareTo(rhs.displayName, ignoreCase = true)
            if (nameCmp != 0) {
                return@sortedWith nameCmp
            }
            lhs.userId.toHex().compareTo(rhs.userId.toHex())
        }
    }

    /**
     * Filters messages belonging to [peerUserId] (matching explicit [DeliveredMessageItem.peerUserId],
     * falling back to legacy hopTraceDisplay substring match only when `peerUserId == null`)
     * and returns them in chronological order (`timestampMs` ascending).
     */
    fun messagesForPeer(
        peerUserId: Bytes8,
        friendName: String,
        messages: List<DeliveredMessageItem>,
    ): List<DeliveredMessageItem> {
        val peerShort = peerUserId.shortHex()
        return messages
            .filter { m ->
                val explicitPeer = m.peerUserId
                if (explicitPeer != null) {
                    explicitPeer == peerUserId
                } else {
                    m.hopTraceDisplay.contains(friendName, ignoreCase = true) ||
                        m.hopTraceDisplay.contains(peerShort, ignoreCase = true)
                }
            }
            .sortedBy { it.timestampMs }
    }
}
