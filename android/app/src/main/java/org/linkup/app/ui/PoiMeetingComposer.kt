package org.linkup.app.ui

import org.linkup.app.ble.PairedFriendRecord
import org.linkup.app.protocol.BleSpec
import org.linkup.app.protocol.Bytes8

/**
 * Shared cross-platform English strings for POI meeting-point messages (e3fb4c89 / 10e71343),
 * matching iOS POIMeetingComposer and docs/design/terminology.md.
 */
object PoiMeetingStrings {
    const val ACTION_MEET_HERE = "Meet here \u00B7 Send to a friend"
    const val OPEN_ON_MAP = "Open on map"
    const val CONFIRM_TITLE = "Send this message?"
    const val CONFIRM_SEND = "Send message"
    const val CANCEL = "Cancel"
    const val NO_FRIENDS_TITLE = "No friends added yet"
    const val NO_FRIENDS_DETAIL = "No friends added yet. Scan a friend's LinkUp code in Conversations first."
    const val CHOOSE_FRIEND_ERROR = "Choose a friend before sending."
    const val FRIEND_REMOVED_ERROR = "Selected friend is no longer in your friends list."
}

/**
 * Pure helper for building editable festival POI meeting-point messages.
 * Uses only the POI display name — never shares GPS coordinates, never alters wire protocol or storage.
 */
object PoiMeetingComposer {
    fun defaultMessage(poiName: String): String {
        val trimmed = poiName.trim()
        if (trimmed.isEmpty()) return "Meet here?"
        return "Meet at $trimmed?"
    }
}

/**
 * Optional festival map POI metadata for MEET-1 (3fa322a9).
 * Coordinates come strictly from the bundled map POI — never from the user's GPS position.
 */
data class PoiMeetingTarget(
    val poiId: String,
    val displayName: String,
    val lat: Double,
    val lon: Double,
)

/**
 * Pure, testable controller driving recipient selection, editable meeting text, explicit
 * confirmation gate, and send-failure handling for Android POI meeting messages (e3fb4c89 / MEET-1).
 */
class PoiMeetingDraftController(
    val poiName: String,
    val meetingTarget: PoiMeetingTarget? = null,
) {
    var selectedFriendId: Bytes8? = null
    var messageText: String = PoiMeetingComposer.defaultMessage(poiName)
    var isConfirmationPresented: Boolean = false
        private set
    var errorMessage: String? = null
        private set
    var didSendSuccessfully: Boolean = false
        private set
    var lastSentRecipientName: String? = null
        private set

    val trimmedMessage: String
        get() = messageText.trim()

    /**
     * Final message text sent over BLE. Appends the MEET-1 `linkup://meet?...` last line
     * when [meetingTarget] has a valid POI id inside festival bounds; truncates sentence
     * safely on grapheme boundaries to stay within 280 UTF-8 bytes.
     */
    fun formattedOutgoingText(): String {
        val target = meetingTarget
        if (target != null && MeetLinkCodec.canFormat(target.poiId, target.lat, target.lon)) {
            return MeetLinkCodec.formatMessage(messageText, target.poiId, target.lat, target.lon).message
        }
        return trimmedMessage
    }

    val trimmedUtf8ByteCount: Int
        get() = formattedOutgoingText().toByteArray(Charsets.UTF_8).size

    fun selectedFriend(pairedFriends: List<PairedFriendRecord>): PairedFriendRecord? {
        val id = selectedFriendId ?: return null
        return pairedFriends.firstOrNull { it.userId == id }
    }

    fun canRequestConfirmation(pairedFriends: List<PairedFriendRecord>): Boolean {
        if (pairedFriends.isEmpty() || selectedFriend(pairedFriends) == null) return false
        return trimmedUtf8ByteCount in BleSpec.MSG_PAYLOAD_MIN..BleSpec.MSG_PAYLOAD_MAX
    }

    /** Validates recipient and edited text, then opens the explicit confirmation gate without sending. */
    fun requestConfirmation(pairedFriends: List<PairedFriendRecord>): Boolean {
        didSendSuccessfully = false
        if (pairedFriends.isEmpty()) {
            errorMessage = PoiMeetingStrings.NO_FRIENDS_DETAIL
            isConfirmationPresented = false
            return false
        }
        if (selectedFriend(pairedFriends) == null) {
            errorMessage = PoiMeetingStrings.CHOOSE_FRIEND_ERROR
            isConfirmationPresented = false
            return false
        }
        val bytes = trimmedUtf8ByteCount
        if (bytes !in BleSpec.MSG_PAYLOAD_MIN..BleSpec.MSG_PAYLOAD_MAX) {
            errorMessage = "Choose a shorter message."
            isConfirmationPresented = false
            return false
        }
        errorMessage = null
        isConfirmationPresented = true
        return true
    }

    /** Cancels confirmation without sending anything. */
    fun cancelConfirmation() {
        isConfirmationPresented = false
    }

    /** Cancels the entire draft without sending anything. */
    fun cancelDraft() {
        isConfirmationPresented = false
        didSendSuccessfully = false
    }

    /** Sends the edited message ONLY after explicit confirmation via [requestConfirmation]. */
    fun confirmAndSend(
        pairedFriends: List<PairedFriendRecord>,
        sendAction: (PairedFriendRecord, String) -> Boolean,
    ): Boolean {
        if (!isConfirmationPresented) return false
        isConfirmationPresented = false

        val friend = selectedFriend(pairedFriends)
        if (friend == null) {
            errorMessage = PoiMeetingStrings.FRIEND_REMOVED_ERROR
            didSendSuccessfully = false
            return false
        }
        val text = formattedOutgoingText()
        val bytes = text.toByteArray(Charsets.UTF_8).size
        if (bytes !in BleSpec.MSG_PAYLOAD_MIN..BleSpec.MSG_PAYLOAD_MAX) {
            errorMessage = "Choose a shorter message."
            didSendSuccessfully = false
            return false
        }
        return if (sendAction(friend, text)) {
            errorMessage = null
            didSendSuccessfully = true
            lastSentRecipientName = friend.displayName
            true
        } else {
            errorMessage = "Couldn't send message to ${friend.displayName}. Please try again."
            didSendSuccessfully = false
            false
        }
    }
}
