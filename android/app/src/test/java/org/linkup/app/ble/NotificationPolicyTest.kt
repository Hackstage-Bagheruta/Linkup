package org.linkup.app.ble

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.protocol.Bytes8

class NotificationPolicyTest {

    private val ownId = Bytes8.fromHex("1111111111111111")
    private val friendA = Bytes8.fromHex("2222222222222222")
    private val friendB = Bytes8.fromHex("3333333333333333")

    @Test
    fun notifiesForNewFriendMessageWhenBackgroundedOrDifferentChatOpen() {
        assertTrue(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = null,
                isMuted = false,
                isDuplicate = false,
            )
        )
        assertTrue(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = friendB,
                isMuted = false,
                isDuplicate = false,
            )
        )
    }

    @Test
    fun suppressesOwnDuplicateOpenChatAndMutedMessages() {
        assertFalse(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = ownId,
                ownUserId = ownId,
                activeChatPeerId = null,
                isMuted = false,
                isDuplicate = false,
            )
        )
        assertFalse(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = null,
                isMuted = false,
                isDuplicate = true,
            )
        )
        assertFalse(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = friendA,
                isMuted = false,
                isDuplicate = false,
            )
        )
        assertFalse(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = null,
                isMuted = true,
                isDuplicate = false,
            )
        )
        assertFalse(
            NotificationPolicy.shouldNotifyIncomingMessage(
                senderId = friendA,
                ownUserId = ownId,
                activeChatPeerId = null,
                isMuted = false,
                isDuplicate = false,
                isPaired = false,
            )
        )
    }

    @Test
    fun respectsHidePreviewAndWhitespaceFormatting() {
        assertEquals(
            NotificationPolicy.HIDDEN_PREVIEW_TEXT,
            NotificationPolicy.formatMessagePreview("Secret meetup spot", hidePreview = true),
        )
        assertEquals(
            "Meet at Main Stage",
            NotificationPolicy.formatMessagePreview("  Meet   at\nMain Stage  ", hidePreview = false),
        )
        assertEquals(
            NotificationPolicy.HIDDEN_PREVIEW_TEXT,
            NotificationPolicy.formatMessagePreview("   ", hidePreview = false),
        )
    }
}
