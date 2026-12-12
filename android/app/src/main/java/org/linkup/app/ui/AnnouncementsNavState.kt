package org.linkup.app.ui

/**
 * Pure, testable navigation state for the dedicated full-page Announcements screen (P1 574f3a66 / LOW-5).
 * Replaces the legacy AlertDialog list with a full-page destination that preserves the 3-tab shell,
 * Stages scroll offset, notification deep-link routing, and Android Back handling.
 */
data class AnnouncementsNavSnapshot(
    val isOpen: Boolean = false,
    val returnTab: Int = TAB_STAGES,
    val returnScrollY: Int = 0,
    val openedFromNotification: Boolean = false,
) {
    companion object {
        const val TAB_STAGES = 2
    }
}

data class AnnouncementsCloseResult(
    val wasOpen: Boolean,
    val restoreTab: Int,
    val restoreScrollY: Int,
)

class AnnouncementsNavController(
    initial: AnnouncementsNavSnapshot = AnnouncementsNavSnapshot(),
) {
    private var state: AnnouncementsNavSnapshot = initial

    fun snapshot(): AnnouncementsNavSnapshot = state

    fun isOpen(): Boolean = state.isOpen

    fun openFromStages(currentScrollY: Int): AnnouncementsNavSnapshot {
        state = state.copy(
            isOpen = true,
            returnTab = AnnouncementsNavSnapshot.TAB_STAGES,
            returnScrollY = currentScrollY.coerceAtLeast(0),
            openedFromNotification = false,
        )
        return state
    }

    fun openFromNotification(): AnnouncementsNavSnapshot {
        state = state.copy(
            isOpen = true,
            returnTab = AnnouncementsNavSnapshot.TAB_STAGES,
            returnScrollY = if (state.isOpen) state.returnScrollY else 0,
            openedFromNotification = true,
        )
        return state
    }

    fun close(): AnnouncementsCloseResult {
        if (!state.isOpen) {
            return AnnouncementsCloseResult(
                wasOpen = false,
                restoreTab = state.returnTab,
                restoreScrollY = state.returnScrollY,
            )
        }
        val tab = state.returnTab
        val scrollY = state.returnScrollY
        state = state.copy(isOpen = false, openedFromNotification = false)
        return AnnouncementsCloseResult(
            wasOpen = true,
            restoreTab = tab,
            restoreScrollY = scrollY,
        )
    }

    fun handleBackPress(): Boolean = close().wasOpen

    fun toStateMap(): Map<String, String> = linkedMapOf(
        KEY_OPEN to state.isOpen.toString(),
        KEY_RETURN_TAB to state.returnTab.toString(),
        KEY_RETURN_SCROLL_Y to state.returnScrollY.toString(),
        KEY_FROM_NOTIF to state.openedFromNotification.toString(),
    )

    fun restoreFromStateMap(values: Map<String, String?>) {
        val open = values[KEY_OPEN]?.toBooleanStrictOrNull() ?: false
        val tab = values[KEY_RETURN_TAB]?.toIntOrNull()?.coerceIn(0, 2) ?: AnnouncementsNavSnapshot.TAB_STAGES
        val scrollY = values[KEY_RETURN_SCROLL_Y]?.toIntOrNull()?.coerceAtLeast(0) ?: 0
        val fromNotif = values[KEY_FROM_NOTIF]?.toBooleanStrictOrNull() ?: false
        state = AnnouncementsNavSnapshot(
            isOpen = open,
            returnTab = tab,
            returnScrollY = scrollY,
            openedFromNotification = fromNotif,
        )
    }

    companion object {
        const val KEY_OPEN = "linkup.announcements_open"
        const val KEY_RETURN_TAB = "linkup.announcements_return_tab"
        const val KEY_RETURN_SCROLL_Y = "linkup.announcements_return_scroll_y"
        const val KEY_FROM_NOTIF = "linkup.announcements_from_notif"
    }
}
