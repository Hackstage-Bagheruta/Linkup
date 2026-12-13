package org.linkup.app.ui

/**
 * FIELD-MAP (`4e3dc1fd`), Android half: the MainActivity tab state that has to survive a
 * configuration change.
 *
 * Before this, the selected tab survived only *incidentally*: `MainActivity.selectTab()` mirrors the
 * index into `ConversationNavController` and `onSaveInstanceState` writes that controller's
 * `KEY_ACTIVE_TAB`. Two things did not survive at all:
 *  - `stagesMapMode` — the Stages tab's List | Map sub-mode. Rotating while the map is showing dropped
 *    the user onto the Stages *list* and destroyed the map view;
 *  - the Stages list scroll offset (`mainScrollView.scrollY` was only captured for the Conversations
 *    tab), so rotating on the Stages list jumped back to the top.
 *
 * Keeping the codec here (pure, no Android types) means the round-trip is unit-tested and the key
 * names cannot drift between the save path and the restore path.
 */
internal data class MainTabState(
    val activeTab: Int,
    val stagesMapMode: Boolean = false,
    val stagesScrollY: Int = 0,
) {
    companion object {
        const val TAB_RADAR = 0
        const val TAB_CONVERSATIONS = 1
        const val TAB_STAGES = 2

        /** Instance-state keys. These are part of the saved-state contract: do not rename. */
        const val KEY_ACTIVE_TAB = "linkup.main.active_tab"
        const val KEY_STAGES_MAP_MODE = "linkup.main.stages_map_mode"
        const val KEY_STAGES_SCROLL_Y = "linkup.main.stages_scroll_y"

        /** First launch: Radar, list mode, top of the list. */
        val DEFAULT = MainTabState(activeTab = TAB_RADAR)
    }

    fun scrollToRestore(): Int = if (activeTab == TAB_STAGES) stagesScrollY else 0
}

internal object MainTabStateCodec {

    fun toMap(state: MainTabState): Map<String, String> = linkedMapOf(
        MainTabState.KEY_ACTIVE_TAB to state.activeTab.toString(),
        MainTabState.KEY_STAGES_MAP_MODE to state.stagesMapMode.toString(),
        MainTabState.KEY_STAGES_SCROLL_Y to state.stagesScrollY.toString(),
    )

    /**
     * The tab this bundle saved, clamped to a real tab, or `null` when the bundle predates FIELD-MAP
     * (no key at all) or carries a value that is not a number.
     */
    fun savedTab(values: Map<String, String?>): Int? = values[MainTabState.KEY_ACTIVE_TAB]
        ?.trim()
        ?.toIntOrNull()
        ?.coerceIn(MainTabState.TAB_RADAR, MainTabState.TAB_STAGES)

    /**
     * `true` when the bundle was written by a build that knows the FIELD-MAP keys.
     *
     * A `false` here is the upgrade path: the instance state came from a build before this change, so
     * the only tab information in it is `ConversationNavController.KEY_ACTIVE_TAB`. Restore must keep
     * that tab (review `8314`) instead of overriding it with [MainTabState.DEFAULT].
     */
    fun hasSavedTab(values: Map<String, String?>): Boolean =
        values[MainTabState.KEY_ACTIVE_TAB]?.trim()?.toIntOrNull() != null

    /**
     * Rebuilds the state from saved values, tolerating a missing bundle, an out-of-range tab from an
     * older build, and a "map mode" flag left behind by a version where the tab was not clamped.
     *
     * [fallbackTab] is the tab the caller has ALREADY restored from another source — on an upgrade
     * from a pre-FIELD-MAP build that is `ConversationNavController`'s tab, and it must win over
     * [MainTabState.DEFAULT]: a saved `Stages` tab must not come back as `Radar` (review `8314`).
     *
     * Invariants: the tab is always one of the three real tabs, the map sub-mode can only be on while
     * the Stages tab is selected, and a scroll offset is never negative.
     */
    fun fromMap(
        values: Map<String, String?>,
        fallbackTab: Int = MainTabState.DEFAULT.activeTab,
    ): MainTabState {
        val tab = savedTab(values)
            ?: fallbackTab.coerceIn(MainTabState.TAB_RADAR, MainTabState.TAB_STAGES)
        val mapMode = values[MainTabState.KEY_STAGES_MAP_MODE]?.trim()?.equals("true", ignoreCase = true) == true
        val scrollY = values[MainTabState.KEY_STAGES_SCROLL_Y]
            ?.trim()
            ?.toIntOrNull()
            ?.coerceAtLeast(0)
            ?: 0
        return MainTabState(
            activeTab = tab,
            stagesMapMode = mapMode && tab == MainTabState.TAB_STAGES,
            stagesScrollY = if (tab == MainTabState.TAB_STAGES) scrollY else 0,
        )
    }
}
