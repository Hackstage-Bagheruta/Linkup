package org.linkup.app.ble

import org.linkup.app.protocol.Bytes8
import org.linkup.app.ui.MeetLinkCodec

/**
 * Pure notification decision policy for LOW-9 (offline BLE local notifications).
 *
 * Keeps all suppression rules deterministic and unit-testable without Android Context:
 * - Never notify for own messages (`senderId == ownUserId`)
 * - Never notify for duplicate frames (`isDuplicate == true`, §6.1 dedup)
 * - Never notify when the user is actively viewing that friend's chat (`activeChatPeerId == senderId`)
 * - Never notify when notifications are muted (`isMuted == true`)
 */
object NotificationPolicy {

    const val HIDDEN_PREVIEW_TEXT = "New message"
    const val MEETING_POINT_PREVIEW_TEXT = "Meeting point"
    const val MAX_PREVIEW_CHARS = 120
    const val ANDROID_TIRAMISU_API = 33

    fun shouldPromptNotificationsAtLaunch(
        sdkInt: Int,
        isPermissionGranted: Boolean,
        alreadyPrompted: Boolean,
    ): Boolean {
        if (sdkInt < ANDROID_TIRAMISU_API) return false
        if (isPermissionGranted) return false
        if (alreadyPrompted) return false
        return true
    }

    fun shouldShowNotificationsOffBanner(
        sdkInt: Int,
        isPermissionGranted: Boolean,
        isMuted: Boolean,
        areNotificationsEnabled: Boolean = true,
    ): Boolean {
        if (isMuted) return true
        // Any API: the user can switch app notifications off in system settings.
        if (!areNotificationsEnabled) return true
        return sdkInt >= ANDROID_TIRAMISU_API && !isPermissionGranted
    }

    fun shouldNotifyIncomingMessage(
        senderId: Bytes8,
        ownUserId: Bytes8,
        activeChatPeerId: Bytes8?,
        isMuted: Boolean,
        isDuplicate: Boolean,
        isPaired: Boolean = true,
    ): Boolean {
        if (isDuplicate) return false
        if (isMuted) return false
        if (!isPaired) return false
        if (senderId == ownUserId) return false
        if (activeChatPeerId != null && activeChatPeerId == senderId) return false
        return true
    }

    fun shouldNotifyBroadcast(
        isMuted: Boolean,
        isDuplicate: Boolean,
    ): Boolean = !isMuted && !isDuplicate

    fun formatMessagePreview(rawText: String, hidePreview: Boolean): String {
        if (hidePreview) return HIDDEN_PREVIEW_TEXT
        val parsedMeet = MeetLinkCodec.parseMessage(rawText)
        val effective = if (parsedMeet != null) {
            parsedMeet.sentence.ifBlank { MEETING_POINT_PREVIEW_TEXT }
        } else {
            rawText
        }
        val clean = effective.trim().replace(Regex("\\s+"), " ")
        if (clean.isEmpty()) return HIDDEN_PREVIEW_TEXT
        return if (clean.length <= MAX_PREVIEW_CHARS) clean else clean.take(MAX_PREVIEW_CHARS - 1) + "\u2026"
    }
}
