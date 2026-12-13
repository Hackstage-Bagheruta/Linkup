package org.linkup.app.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * FIELD-MAP (`4e3dc1fd`): the tab selection must survive a configuration change, including the Stages
 * tab's List | Map sub-mode and its scroll offset. Before this, the tab survived only through the
 * Conversations controller's incidental `KEY_ACTIVE_TAB`, and the sub-mode/scroll were not saved at all
 * (rotate on Stages→Map and you landed on the Stages list with the map view destroyed).
 *
 * The last four tests are the upgrade path from review `8314`: a bundle written by a build that predates
 * these keys has no `linkup.main.active_tab`, and the tab that `ConversationNavController` already
 * restored has to win. Defaulting to Radar sent a user who was on Stages (or on a conversation) back to
 * the Radar tab on the first launch after the update.
 */
class MainTabStateTest {

    @Test
    fun everyTabRoundTrips() {
        for (tab in listOf(MainTabState.TAB_RADAR, MainTabState.TAB_CONVERSATIONS, MainTabState.TAB_STAGES)) {
            val state = MainTabState(activeTab = tab, stagesScrollY = 640)
            val restored = MainTabStateCodec.fromMap(MainTabStateCodec.toMap(state))
            assertEquals("tab $tab must survive rotation", tab, restored.activeTab)
        }
    }

    @Test
    fun stagesMapModeRoundTrips() {
        val state = MainTabState(activeTab = MainTabState.TAB_STAGES, stagesMapMode = true)
        val restored = MainTabStateCodec.fromMap(MainTabStateCodec.toMap(state))
        assertEquals(MainTabState.TAB_STAGES, restored.activeTab)
        assertTrue("Stages→Map must not fall back to the list on rotation", restored.stagesMapMode)
    }

    @Test
    fun stagesScrollRoundTripsButIsIrrelevantOnOtherTabs() {
        val onStages = MainTabState(activeTab = MainTabState.TAB_STAGES, stagesScrollY = 1_234)
        assertEquals(1_234, MainTabStateCodec.fromMap(MainTabStateCodec.toMap(onStages)).stagesScrollY)

        val onRadar = MainTabState(activeTab = MainTabState.TAB_RADAR, stagesScrollY = 1_234)
        val restored = MainTabStateCodec.fromMap(MainTabStateCodec.toMap(onRadar))
        assertEquals("Radar must not inherit the Stages scroll", 0, restored.stagesScrollY)
        assertEquals(0, restored.scrollToRestore())
    }

    @Test
    fun emptyBundleFallsBackToRadar() {
        val restored = MainTabStateCodec.fromMap(emptyMap())
        assertEquals(MainTabState.DEFAULT, restored)
        assertEquals(MainTabState.TAB_RADAR, restored.activeTab)
        assertFalse(restored.stagesMapMode)
    }

    @Test
    fun outOfRangeOrCorruptValuesAreClamped() {
        assertEquals(
            MainTabState.TAB_STAGES,
            MainTabStateCodec.fromMap(mapOf(MainTabState.KEY_ACTIVE_TAB to "7")).activeTab,
        )
        assertEquals(
            MainTabState.TAB_RADAR,
            MainTabStateCodec.fromMap(mapOf(MainTabState.KEY_ACTIVE_TAB to "-3")).activeTab,
        )
        assertEquals(
            MainTabState.TAB_RADAR,
            MainTabStateCodec.fromMap(mapOf(MainTabState.KEY_ACTIVE_TAB to "not-a-tab")).activeTab,
        )
        assertEquals(
            0,
            MainTabStateCodec.fromMap(
                mapOf(
                    MainTabState.KEY_ACTIVE_TAB to "2",
                    MainTabState.KEY_STAGES_SCROLL_Y to "-999",
                ),
            ).stagesScrollY,
        )
    }

    @Test
    fun mapModeIsImpossibleAwayFromTheStagesTab() {
        // A stale/foreign bundle must not leave the stage map host visible over Radar or Conversations.
        for (tab in listOf(MainTabState.TAB_RADAR, MainTabState.TAB_CONVERSATIONS)) {
            val restored = MainTabStateCodec.fromMap(
                mapOf(
                    MainTabState.KEY_ACTIVE_TAB to tab.toString(),
                    MainTabState.KEY_STAGES_MAP_MODE to "true",
                ),
            )
            assertFalse("map mode on tab $tab", restored.stagesMapMode)
        }
    }

    @Test
    fun legacyBundleWithoutTheNewKeysKeepsTheRestoredTab() {
        val legacy = emptyMap<String, String?>()
        assertFalse("an empty bundle is a pre-FIELD-MAP bundle", MainTabStateCodec.hasSavedTab(legacy))
        for (tab in listOf(MainTabState.TAB_RADAR, MainTabState.TAB_CONVERSATIONS, MainTabState.TAB_STAGES)) {
            val restored = MainTabStateCodec.fromMap(legacy, fallbackTab = tab)
            assertEquals("legacy bundle, tab restored elsewhere was $tab", tab, restored.activeTab)
            assertFalse("the map sub-mode did not exist in that build", restored.stagesMapMode)
            assertEquals(0, restored.scrollToRestore())
        }
    }

    @Test
    fun aSavedTabAlwaysBeatsTheFallback() {
        val saved = MainTabStateCodec.toMap(MainTabState(activeTab = MainTabState.TAB_RADAR))
        assertTrue(MainTabStateCodec.hasSavedTab(saved))
        assertEquals(
            "the bundle's own tab must win over the tab restored elsewhere",
            MainTabState.TAB_RADAR,
            MainTabStateCodec.fromMap(saved, fallbackTab = MainTabState.TAB_STAGES).activeTab,
        )
    }

    @Test
    fun unreadableTabValueIsTreatedAsALegacyBundleNotAsRadar() {
        val corrupt = mapOf(MainTabState.KEY_ACTIVE_TAB to "not-a-tab")
        assertFalse(MainTabStateCodec.hasSavedTab(corrupt))
        assertEquals(
            MainTabState.TAB_STAGES,
            MainTabStateCodec.fromMap(corrupt, fallbackTab = MainTabState.TAB_STAGES).activeTab,
        )
        // An out-of-range NUMBER is still a saved tab: it clamps exactly as before, never falls back.
        val outOfRange = mapOf(MainTabState.KEY_ACTIVE_TAB to "7")
        assertTrue(MainTabStateCodec.hasSavedTab(outOfRange))
        assertEquals(
            MainTabState.TAB_STAGES,
            MainTabStateCodec.fromMap(outOfRange, fallbackTab = MainTabState.TAB_RADAR).activeTab,
        )
    }

    @Test
    fun bundleFromThisBuildRestoresTheSubModeAndScroll() {
        // Recreation after the update installed: the map sub-mode and the Stages scroll are present and
        // must win, with the fallback only ever a tie-breaker for a missing key.
        val saved = MainTabStateCodec.toMap(
            MainTabState(
                activeTab = MainTabState.TAB_STAGES,
                stagesMapMode = true,
                stagesScrollY = 88,
            ),
        )
        val restored = MainTabStateCodec.fromMap(saved, fallbackTab = MainTabState.TAB_RADAR)
        assertEquals(MainTabState.TAB_STAGES, restored.activeTab)
        assertTrue(restored.stagesMapMode)
        assertEquals(88, restored.stagesScrollY)
        assertEquals(88, restored.scrollToRestore())
    }

    @Test
    fun defaultFallbackIsStillRadar() {
        // The no-argument call is what a caller without a second source of truth gets, and it is
        // unchanged: first launch and a bundle with no tab stay on Radar.
        assertEquals(MainTabState.TAB_RADAR, MainTabStateCodec.fromMap(emptyMap()).activeTab)
        assertEquals(
            MainTabState.TAB_RADAR,
            MainTabStateCodec.fromMap(mapOf(MainTabState.KEY_ACTIVE_TAB to "not-a-tab")).activeTab,
        )
    }

    @Test
    fun keysAreTheDocumentedContract() {
        // Renaming a key silently breaks restore on devices that saved state with the old build, so the
        // wire names are pinned here exactly as they were shipped.
        assertEquals("linkup.main.active_tab", MainTabState.KEY_ACTIVE_TAB)
        assertEquals("linkup.main.stages_map_mode", MainTabState.KEY_STAGES_MAP_MODE)
        assertEquals("linkup.main.stages_scroll_y", MainTabState.KEY_STAGES_SCROLL_Y)
    }
}
