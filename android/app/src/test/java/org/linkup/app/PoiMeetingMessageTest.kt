package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.ConversationHistoryStore
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.PairedFriendRecord
import org.linkup.app.protocol.Bytes8
import org.linkup.app.protocol.OrgKeyStore
import org.linkup.app.protocol.RelayEngine
import org.linkup.app.ui.PoiMeetingComposer
import org.linkup.app.ui.PoiMeetingDraftController
import org.linkup.app.ui.PoiMeetingStrings

/**
 * e3fb4c89 Android Beach, Please! POI meeting-point message tests.
 *
 * Covers:
 * 1. Exact POI prefill & cross-platform English strings parity with iOS (10e71343).
 * 2. Edited text retained & NO send before explicit confirmation.
 * 3. Cancel confirmation & cancel draft send nothing.
 * 4. No paired friends shows clear empty state & blocks send.
 * 5. Unselected recipient blocks confirmation & send.
 * 6. Send failure retains edited text & surfaces error.
 * 7. Confirmed send routes through existing message path and appears in recipient's conversation
 *    with zero GPS coordinates or wire changes.
 * 8. Blank / oversized (>280B) messages rejected cleanly.
 */
class PoiMeetingMessageTest {

    private val ownId = Bytes8.fromHex("1111111111111111")
    private val alice = PairedFriendRecord(Bytes8.fromHex("aaaaaaaaaaaaaaaa"), "Alice", 1_000L)
    private val bob = PairedFriendRecord(Bytes8.fromHex("bbbbbbbbbbbbbbbb"), "Bob", 2_000L)

    @Test
    fun defaultMessagePrefillsExactPoiNameAndMatchesSharedEnglishStrings() {
        assertEquals("Meet at Main Stage?", PoiMeetingComposer.defaultMessage("Main Stage"))
        assertEquals("Meet at Food Court North?", PoiMeetingComposer.defaultMessage("  Food Court North  "))
        assertEquals("Meet at First Aid / Medical?", PoiMeetingComposer.defaultMessage("First Aid / Medical"))
        assertEquals("Meet here?", PoiMeetingComposer.defaultMessage("   "))

        assertEquals("Meet here \u00B7 Send to a friend", PoiMeetingStrings.ACTION_MEET_HERE)
        assertEquals("Send this message?", PoiMeetingStrings.CONFIRM_TITLE)
        assertEquals("Send message", PoiMeetingStrings.CONFIRM_SEND)
        assertEquals("Cancel", PoiMeetingStrings.CANCEL)
        assertEquals("No friends added yet", PoiMeetingStrings.NO_FRIENDS_TITLE)
    }

    @Test
    fun editedTextIsRetainedAndNeverSentBeforeExplicitConfirmation() {
        val controller = PoiMeetingDraftController("Main Stage")
        assertEquals("Meet at Main Stage?", controller.messageText)
        assertNull(controller.selectedFriendId)

        controller.selectedFriendId = alice.userId
        controller.messageText = "Meet at Main Stage right side in 10 min?"

        var sendCount = 0
        // Direct confirmAndSend without requestConfirmation MUST send nothing!
        assertFalse(controller.confirmAndSend(listOf(alice, bob)) { _, _ -> sendCount++; true })
        assertEquals(0, sendCount)
        assertFalse(controller.didSendSuccessfully)

        // requestConfirmation opens confirmation gate without sending.
        assertTrue(controller.requestConfirmation(listOf(alice, bob)))
        assertTrue(controller.isConfirmationPresented)
        assertEquals(0, sendCount)
        assertEquals("Meet at Main Stage right side in 10 min?", controller.trimmedMessage)
    }

    @Test
    fun cancelConfirmationAndCancelDraftSendNothing() {
        val controller = PoiMeetingDraftController("Food Court North")
        controller.selectedFriendId = bob.userId

        assertTrue(controller.requestConfirmation(listOf(alice, bob)))
        assertTrue(controller.isConfirmationPresented)

        controller.cancelConfirmation()
        assertFalse(controller.isConfirmationPresented)

        var sent = false
        assertFalse(controller.confirmAndSend(listOf(alice, bob)) { _, _ -> sent = true; true })
        assertFalse(sent)

        controller.cancelDraft()
        assertFalse(controller.didSendSuccessfully)
    }

    @Test
    fun noPairedFriendsShowsClearEmptyStateAndBlocksSend() {
        val controller = PoiMeetingDraftController("First Aid / Medical")
        assertFalse(controller.canRequestConfirmation(emptyList()))
        assertFalse(controller.requestConfirmation(emptyList()))
        assertFalse(controller.isConfirmationPresented)
        assertNotNull(controller.errorMessage)
        assertTrue(controller.errorMessage!!.contains(PoiMeetingStrings.NO_FRIENDS_TITLE))
    }

    @Test
    fun unselectedRecipientBlocksConfirmationAndSend() {
        val controller = PoiMeetingDraftController("Main Stage")
        assertFalse(controller.canRequestConfirmation(listOf(alice, bob)))
        assertFalse(controller.requestConfirmation(listOf(alice, bob)))
        assertEquals(PoiMeetingStrings.CHOOSE_FRIEND_ERROR, controller.errorMessage)
        assertFalse(controller.isConfirmationPresented)
    }

    @Test
    fun sendFailureRetainsEditedTextAndSurfacesError() {
        val controller = PoiMeetingDraftController("Main Stage")
        controller.selectedFriendId = alice.userId
        val edited = "Meet at Main Stage near sound booth!"
        controller.messageText = edited

        assertTrue(controller.requestConfirmation(listOf(alice)))
        val ok = controller.confirmAndSend(listOf(alice)) { _, _ -> false }
        assertFalse(ok)
        assertFalse(controller.didSendSuccessfully)
        assertEquals(edited, controller.messageText)
        assertNotNull(controller.errorMessage)
        assertTrue(controller.errorMessage!!.contains("Alice"))
    }

    @Test
    fun confirmedSendAppearsInRecipientConversationWithoutCoordinates() {
        val relay = RelayEngine(ownUserId = ownId, orgKeyStore = OrgKeyStore())
        val history = ConversationHistoryStore(null)

        val controller = PoiMeetingDraftController("Main Stage")
        controller.selectedFriendId = alice.userId
        controller.messageText = "Meet at Main Stage by the left speakers?"

        assertTrue(controller.requestConfirmation(listOf(alice, bob)))
        val ok = controller.confirmAndSend(listOf(alice, bob)) { friend, text ->
            val frame = relay.originateMessage(dstUserId = friend.userId, text = text, needsReceipt = true)
            history.addMessage(
                DeliveredMessageItem(
                    msgId = frame.msgId,
                    text = text,
                    hopTraceDisplay = "me -> ${friend.displayName}",
                    timestampMs = 10_000L,
                    isOutgoing = true,
                    peerUserId = friend.userId,
                ),
            )
            true
        }

        assertTrue(ok)
        assertTrue(controller.didSendSuccessfully)
        assertEquals("Alice", controller.lastSentRecipientName)
        assertNull(controller.errorMessage)

        val aliceMsgs = history.messagesForPeer(alice.userId, alice.displayName)
        assertEquals(1, aliceMsgs.size)
        assertEquals("Meet at Main Stage by the left speakers?", aliceMsgs.single().text)
        assertTrue(history.messagesForPeer(bob.userId, bob.displayName).isEmpty())
    }

    @Test
    fun blankOrOversizedMessageRejectedCleanly() {
        val controller = PoiMeetingDraftController("Main Stage")
        controller.selectedFriendId = alice.userId

        controller.messageText = "   "
        assertFalse(controller.canRequestConfirmation(listOf(alice)))
        assertFalse(controller.requestConfirmation(listOf(alice)))
        assertNotNull(controller.errorMessage)

        controller.messageText = "a".repeat(281)
        assertFalse(controller.canRequestConfirmation(listOf(alice)))
        assertFalse(controller.requestConfirmation(listOf(alice)))
        assertNotNull(controller.errorMessage)
    }
}
