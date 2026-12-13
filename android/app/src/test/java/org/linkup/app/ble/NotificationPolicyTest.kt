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
    fun promptsOnceAtLaunchOnlyOnApi33PlusWhenNotGranted() {
        assertFalse(
            NotificationPolicy.shouldPromptNotificationsAtLaunch(
                sdkInt = 32,
                isPermissionGranted = false,
                alreadyPrompted = false,
            )
        )
        assertTrue(
            NotificationPolicy.shouldPromptNotificationsAtLaunch(
                sdkInt = 33,
                isPermissionGranted = false,
                alreadyPrompted = false,
            )
        )
        assertFalse(
            NotificationPolicy.shouldPromptNotificationsAtLaunch(
                sdkInt = 33,
                isPermissionGranted = false,
                alreadyPrompted = true,
            )
        )
        assertFalse(
            NotificationPolicy.shouldPromptNotificationsAtLaunch(
                sdkInt = 34,
                isPermissionGranted = true,
                alreadyPrompted = false,
            )
        )
    }

    @Test
    fun showsNotificationsOffBannerWhenDeniedOrMuted() {
        assertFalse(
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = 34,
                isPermissionGranted = true,
                isMuted = false,
            )
        )
        assertTrue(
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = 34,
                isPermissionGranted = false,
                isMuted = false,
            )
        )
        assertTrue(
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = 32,
                isPermissionGranted = true,
                isMuted = true,
            )
        )
        // API < 33: no runtime permission, but notifications switched off in system settings.
        assertTrue(
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = 32,
                isPermissionGranted = true,
                isMuted = false,
                areNotificationsEnabled = false,
            )
        )
        assertFalse(
            NotificationPolicy.shouldShowNotificationsOffBanner(
                sdkInt = 32,
                isPermissionGranted = true,
                isMuted = false,
                areNotificationsEnabled = true,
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
