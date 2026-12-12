package org.linkup.app.ui

import org.linkup.app.ble.DeliveredMessageItem
import org.linkup.app.ble.MessageDeliveryStatus
import org.linkup.app.ble.MessageStatusMachine
import org.linkup.app.ble.NotificationPolicy
import org.linkup.app.protocol.Bytes8

/**
 * Pure, testable navigation & row-preview state for the Conversations tab (P1 2a70c643):
 * - Opening a conversation transitions to a dedicated full-page screen (never a modal/popup).
 * - Returning via back restores the Conversations list scroll position and last selected row.
 * - Instance-state serialization preserves the open conversation, draft, scrollY, and selection
 *   across configuration changes / refreshes / direct navigation.
 */
data class ConversationNavSnapshot(
    val activeTab: Int = ConversationNavController.TAB_RADAR,
    val openPeerHex: String? = null,
    val openPeerName: String? = null,
    val lastSelectedPeerHex: String? = null,
    val listScrollY: Int = 0,
    val draftText: String = "",
) {
    val isConversationOpen: Boolean get() = !openPeerHex.isNullOrBlank()
}

data class ConversationCloseResult(
    val wasOpen: Boolean,
    val restoreScrollY: Int,
    val selectedPeerHex: String?,
)

class ConversationNavController(
    initial: ConversationNavSnapshot = ConversationNavSnapshot(),
) {
    private var state: ConversationNavSnapshot = initial

    fun snapshot(): ConversationNavSnapshot = state

    fun isConversationOpen(): Boolean = state.isConversationOpen

    fun openPeerId(): Bytes8? =
        state.openPeerHex?.let { runCatching { Bytes8.fromHex(it) }.getOrNull() }

    fun selectTab(tabIndex: Int) {
        val clamped = tabIndex.coerceIn(TAB_RADAR, TAB_STAGES)
        state = state.copy(
            activeTab = clamped,
            openPeerHex = null,
            openPeerName = null,
            draftText = "",
        )
    }

    /**
     * Opens a dedicated full-page conversation for [peerId], capturing the current
     * Conversations list scroll offset and marking [peerId] as the selected row.
     */
    fun openConversation(
        peerId: Bytes8,
        displayName: String,
        currentListScrollY: Int,
    ): ConversationNavSnapshot {
        val hex = peerId.toHex()
        val switchingPeer = state.openPeerHex != null && state.openPeerHex != hex
        val preservedScroll = if (state.isConversationOpen) {
            state.listScrollY
        } else {
            currentListScrollY.coerceAtLeast(0)
        }
        state = state.copy(
            activeTab = TAB_CONVERSATIONS,
            openPeerHex = hex,
            openPeerName = displayName,
            lastSelectedPeerHex = hex,
            listScrollY = preservedScroll,
            draftText = if (switchingPeer) "" else state.draftText,
        )
        return state
    }

    /** Direct route into a conversation (e.g., intent extra or state restore). */
    fun openDirect(peerHex: String, displayName: String?): Boolean {
        val parsed = runCatching { Bytes8.fromHex(peerHex.trim().lowercase()) }.getOrNull() ?: return false
        val label = displayName?.trim().takeUnless { it.isNullOrEmpty() } ?: parsed.shortHex()
        openConversation(parsed, label, currentListScrollY = state.listScrollY)
        return true
    }

    fun updateDraft(text: String) {
        if (state.isConversationOpen) {
            state = state.copy(draftText = text)
        }
    }

    fun updateOpenPeerDisplayName(resolvedName: String) {
        if (state.isConversationOpen && resolvedName.isNotBlank()) {
            state = state.copy(openPeerName = resolvedName)
        }
    }

    /** Closes the full-page conversation and returns the saved list scrollY + selection. */
    fun closeConversation(): ConversationCloseResult {
        if (!state.isConversationOpen) {
            return ConversationCloseResult(
                wasOpen = false,
                restoreScrollY = state.listScrollY,
                selectedPeerHex = state.lastSelectedPeerHex,
            )
        }
        val restoreY = state.listScrollY
        val selected = state.lastSelectedPeerHex
        state = state.copy(
            activeTab = TAB_CONVERSATIONS,
            openPeerHex = null,
            openPeerName = null,
            draftText = "",
        )
        return ConversationCloseResult(
            wasOpen = true,
            restoreScrollY = restoreY,
            selectedPeerHex = selected,
        )
    }

    /** Handles Android Back button / gesture: closes full-page conversation if open. */
    fun handleBackPress(): Boolean = closeConversation().wasOpen

    fun toStateMap(): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        out[KEY_ACTIVE_TAB] = state.activeTab.toString()
        out[KEY_LIST_SCROLL_Y] = state.listScrollY.toString()
        state.openPeerHex?.let { out[KEY_OPEN_PEER_HEX] = it }
        state.openPeerName?.let { out[KEY_OPEN_PEER_NAME] = it }
        state.lastSelectedPeerHex?.let { out[KEY_SELECTED_PEER_HEX] = it }
        if (state.draftText.isNotEmpty()) {
            out[KEY_DRAFT_TEXT] = state.draftText
        }
        return out
    }

    fun restoreFromStateMap(values: Map<String, String?>) {
        val tab = values[KEY_ACTIVE_TAB]?.toIntOrNull()?.coerceIn(TAB_RADAR, TAB_STAGES) ?: TAB_RADAR
        val scrollY = values[KEY_LIST_SCROLL_Y]?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val openHex = values[KEY_OPEN_PEER_HEX]?.takeIf { runCatching { Bytes8.fromHex(it) }.isSuccess }
        val openName = values[KEY_OPEN_PEER_NAME]?.takeIf { it.isNotBlank() }
        val selectedHex = values[KEY_SELECTED_PEER_HEX]?.takeIf { runCatching { Bytes8.fromHex(it) }.isSuccess }
        val draft = values[KEY_DRAFT_TEXT] ?: ""
        state = ConversationNavSnapshot(
            activeTab = if (openHex != null) TAB_CONVERSATIONS else tab,
            openPeerHex = openHex,
            openPeerName = if (openHex != null) (openName ?: openHex.take(8)) else null,
            lastSelectedPeerHex = selectedHex ?: openHex,
            listScrollY = scrollY,
            draftText = if (openHex != null) draft else "",
        )
    }

    companion object {
        const val TAB_RADAR = 0
        const val TAB_CONVERSATIONS = 1
        const val TAB_STAGES = 2

        const val TAB_LABEL_CONVERSATIONS = "Conversations"
        const val SECTION_LABEL_RECENT_CONVERSATIONS = "Recent Conversations"

        const val KEY_ACTIVE_TAB = "linkup.active_tab"
        const val KEY_OPEN_PEER_HEX = "linkup.open_conv_peer_hex"
        const val KEY_OPEN_PEER_NAME = "linkup.open_conv_peer_name"
        const val KEY_SELECTED_PEER_HEX = "linkup.selected_conv_peer_hex"
        const val KEY_LIST_SCROLL_Y = "linkup.conv_list_scroll_y"
        const val KEY_DRAFT_TEXT = "linkup.conv_draft_text"
    }
}

object ConversationPreviewFormatter {
    fun formatRowSubtitle(uid: Bytes8, latestMessage: DeliveredMessageItem?): String {
        if (latestMessage == null) {
            return "ID: ${uid.shortHex()} \u00B7 Tap to chat"
        }
        val parsedMeet = MeetLinkCodec.parseMessage(latestMessage.text)
        val rawDisplay = if (parsedMeet != null) {
            parsedMeet.sentence.ifBlank { NotificationPolicy.MEETING_POINT_PREVIEW_TEXT }
        } else {
            latestMessage.text
        }
        val cleanText = rawDisplay.replace('\n', ' ').trim()
        val prefix = if (latestMessage.isOutgoing) {
            val status = if (latestMessage.deliveredTrace != null) {
                MessageDeliveryStatus.DELIVERED
            } else {
                latestMessage.deliveryStatus
            }
            "${MessageStatusMachine.previewPrefix(status)}You: "
        } else {
            ""
        }
        return "$prefix$cleanText"
    }
}
