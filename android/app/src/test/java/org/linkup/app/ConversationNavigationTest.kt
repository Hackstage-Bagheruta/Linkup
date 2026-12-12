package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ble.ConversationSorter
import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.PairedFriendRecord
import org.linkup.app.protocol.Bytes8
import org.linkup.app.ui.ConversationNavController
import org.linkup.app.ui.ConversationPreviewFormatter

/**
 * P1 2a70c643 Android Conversations tab & full-page navigation verification tests.
 */
class ConversationNavigationTest {

    private fun id(hex: String): Bytes8 = Bytes8.fromHex(hex)

    @Test
    fun conversationsTabAndSectionLabelsMatchSpec() {
        assertEquals("Conversations", ConversationNavController.TAB_LABEL_CONVERSATIONS)
        assertEquals("Recent Conversations", ConversationNavController.SECTION_LABEL_RECENT_CONVERSATIONS)
    }

    @Test
    fun openingConversationTracksFullPageStateAndBackRestoresScrollAndSelection() {
        val nav = ConversationNavController()
        val alice = id("a1a1a1a1a1a1a1a1")

        nav.selectTab(ConversationNavController.TAB_CONVERSATIONS)
        assertFalse(nav.isConversationOpen())

        // Open full-page conversation while scrolled down to y=420
        val opened = nav.openConversation(alice, "Alice", currentListScrollY = 420)
        assertTrue(opened.isConversationOpen)
        assertEquals(ConversationNavController.TAB_CONVERSATIONS, opened.activeTab)
        assertEquals(alice.toHex(), opened.openPeerHex)
        assertEquals("Alice", opened.openPeerName)
        assertEquals(alice.toHex(), opened.lastSelectedPeerHex)
        assertEquals(420, opened.listScrollY)

        // Back button closes full-page conversation and preserves scrollY + selected row
        val closed = nav.closeConversation()
        assertTrue(closed.wasOpen)
        assertEquals(420, closed.restoreScrollY)
        assertEquals(alice.toHex(), closed.selectedPeerHex)
        assertFalse(nav.isConversationOpen())
        assertEquals(ConversationNavController.TAB_CONVERSATIONS, nav.snapshot().activeTab)
        assertEquals(alice.toHex(), nav.snapshot().lastSelectedPeerHex)
    }

    @Test
    fun systemBackConsumesWhenConversationOpenAndPassesThroughAtRoot() {
        val nav = ConversationNavController()
        val bob = id("b2b2b2b2b2b2b2b2")

        assertFalse(nav.handleBackPress())
        nav.openConversation(bob, "Bob", currentListScrollY = 180)
        assertTrue(nav.handleBackPress())
        assertFalse(nav.isConversationOpen())
        assertEquals(180, nav.snapshot().listScrollY)
        assertFalse(nav.handleBackPress())
    }

    @Test
    fun saveAndRestorePreservesOpenConversationDraftScrollAndSelectionAcrossRefresh() {
        val nav = ConversationNavController()
        val alice = id("a1a1a1a1a1a1a1a1")

        nav.openConversation(alice, "Alice", currentListScrollY = 640)
        nav.updateDraft("Meet at Main Stage")
        val saved = nav.toStateMap()

        val restored = ConversationNavController()
        restored.restoreFromStateMap(saved)

        val snap = restored.snapshot()
        assertTrue(snap.isConversationOpen)
        assertEquals(ConversationNavController.TAB_CONVERSATIONS, snap.activeTab)
        assertEquals(alice, restored.openPeerId())
        assertEquals("Alice", snap.openPeerName)
        assertEquals(alice.toHex(), snap.lastSelectedPeerHex)
        assertEquals(640, snap.listScrollY)
        assertEquals("Meet at Main Stage", snap.draftText)
    }

    @Test
    fun directNavigationOpensConversationAndRejectsMalformedPeerHex() {
        val nav = ConversationNavController()
        val charlie = id("c3c3c3c3c3c3c3c3")

        assertFalse(nav.openDirect("not-hex", "Bad"))
        assertFalse(nav.isConversationOpen())

        assertTrue(nav.openDirect(charlie.toHex(), "Charlie"))
        assertTrue(nav.isConversationOpen())
        assertEquals(charlie, nav.openPeerId())
        assertEquals("Charlie", nav.snapshot().openPeerName)
        assertEquals(ConversationNavController.TAB_CONVERSATIONS, nav.snapshot().activeTab)
        assertNull(nav.closeConversation().let { nav.openPeerId() })
    }

    @Test
    fun recentConversationsSortedByLatestInteractionWithFormattedPreview() {
        val alice = id("a1a1a1a1a1a1a1a1")
        val bob = id("b2b2b2b2b2b2b2b2")
        val friends = listOf(
            PairedFriendRecord(alice, "Alice", pairedAtMs = 10_000L),
            PairedFriendRecord(bob, "Bob", pairedAtMs = 5_000L),
        )
        val msgToBob = DeliveredMessageItem(
            msgId = id("1111111111111111"),
            text = "On my way\nto Main Stage",
            hopTraceDisplay = "me -> Bob",
            timestampMs = 20_000L,
            isOutgoing = true,
            deliveredTrace = "me -> Bob",
            peerUserId = bob,
        )

        val sorted = ConversationSorter.sortPairedFriends(friends, listOf(msgToBob), mapOf(bob to 1L))
        assertEquals(listOf(bob, alice), sorted.map { it.userId })

        assertEquals("\u2713\u2713 You: On my way to Main Stage", ConversationPreviewFormatter.formatRowSubtitle(bob, msgToBob))
        assertEquals("ID: ${alice.shortHex()} \u00B7 Tap to chat", ConversationPreviewFormatter.formatRowSubtitle(alice, null))
    }
}
