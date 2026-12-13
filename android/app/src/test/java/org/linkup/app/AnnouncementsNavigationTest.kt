package org.linkup.app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.linkup.app.ui.AnnouncementsNavController
import org.linkup.app.ui.AnnouncementsNavSnapshot

/**
 * P1 574f3a66 (LOW-5 Android follow-up) dedicated full-page Announcements navigation tests.
 */
class AnnouncementsNavigationTest {

    @Test
    fun openFromStagesTransitionsToFullPageAndBackRestoresStagesScroll() {
        val nav = AnnouncementsNavController()
        assertFalse(nav.isOpen())

        val opened = nav.openFromStages(currentScrollY = 275)
        assertTrue(opened.isOpen)
        assertEquals(AnnouncementsNavSnapshot.TAB_STAGES, opened.returnTab)
        assertEquals(275, opened.returnScrollY)
        assertFalse(opened.openedFromNotification)

        val closed = nav.close()
        assertTrue(closed.wasOpen)
        assertEquals(AnnouncementsNavSnapshot.TAB_STAGES, closed.restoreTab)
        assertEquals(275, closed.restoreScrollY)
        assertFalse(nav.isOpen())
    }

    @Test
    fun systemBackClosesAnnouncementsAndPassesThroughWhenClosed() {
        val nav = AnnouncementsNavController()
        assertFalse(nav.handleBackPress())

        nav.openFromStages(currentScrollY = 120)
        assertTrue(nav.handleBackPress())
        assertFalse(nav.isOpen())
        assertFalse(nav.handleBackPress())
    }

    @Test
    fun notificationDeepLinkOpensFullPageAndReturnsToStagesTab() {
        val nav = AnnouncementsNavController()
        val opened = nav.openFromNotification()
        assertTrue(opened.isOpen)
        assertTrue(opened.openedFromNotification)
        assertEquals(AnnouncementsNavSnapshot.TAB_STAGES, opened.returnTab)

        val closed = nav.close()
        assertTrue(closed.wasOpen)
        assertEquals(AnnouncementsNavSnapshot.TAB_STAGES, closed.restoreTab)
        assertFalse(nav.snapshot().openedFromNotification)
    }

    @Test
    fun saveAndRestorePreservesDedicatedAnnouncementsPageAcrossRecreation() {
        val nav = AnnouncementsNavController()
        nav.openFromStages(currentScrollY = 510)
        val saved = nav.toStateMap()

        val restored = AnnouncementsNavController()
        restored.restoreFromStateMap(saved)

        val snap = restored.snapshot()
        assertTrue(snap.isOpen)
        assertEquals(AnnouncementsNavSnapshot.TAB_STAGES, snap.returnTab)
        assertEquals(510, snap.returnScrollY)
    }
}
