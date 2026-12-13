package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8

/**
 * STUCK-UNKNOWN-SENDER (b7636b55): one confirm-and-delete target for EVERY conversation the Messages tab can
 * show, so an unpaired sender (the F-02 row) gets exactly the same affordance — and the same wording — as a
 * friend's conversation.
 *
 * The defect was never deletion: [ConversationHistoryStore.deleteConversation] was always id-agnostic and
 * inbound MSGs are stored with `peerUserId = frame.srcId`. Nothing in the UI called it for an id that is not a
 * paired friend, so an unknown-sender row could only be cleared by wiping every conversation.
 *
 * POLICY — delete, never block. A plain MSG frame carries no verified signature (`RelayEngine` verifies BCAST /
 * FRIEND_REQ / ACK / CONFIRM only), so `src_id` is an unauthenticated claim. Remembering a dismissed id as
 * blocked would let anyone nearby send one junk frame with a third party's id and thereby censor that person's
 * later messages. So a later message from the same id re-appears as a dismissible unknown-sender row: F-02
 * ("never silently invisible") still holds, every row stays clearable, and each re-appearance needs a fresh
 * `msg_id` (the relay dedup set refuses replays) plus radio presence, so it cannot be used to amplify.
 * Mirrors iOS `ConversationDismissTarget`.
 */
data class ConversationDismissTarget(
    val peerUserId: Bytes8,
    val displayName: String,
    /** `true` for an unpaired inbound sender: the row is read-only apart from this dismissal. */
    val isUnknownSender: Boolean,
) {
    val title: String get() = "Delete conversation"

    val message: String get() = "This deletes all messages with $displayName from this phone only."

    val confirmLabel: String get() = "Delete conversation"
}

object ConversationDismissal {

    /** The dismissal an unpaired-sender row offers. [displayName] is the resolver's name, else the short hex. */
    fun targetForUnknownSender(sender: UnknownSender, displayName: String): ConversationDismissTarget =
        ConversationDismissTarget(
            peerUserId = sender.peerUserId,
            displayName = displayName,
            isUnknownSender = true,
        )

    /** The dismissal a paired friend's conversation offers (unchanged wording). */
    fun targetForFriend(peerUserId: Bytes8, displayName: String): ConversationDismissTarget =
        ConversationDismissTarget(
            peerUserId = peerUserId,
            displayName = displayName,
            isUnknownSender = false,
        )
}
