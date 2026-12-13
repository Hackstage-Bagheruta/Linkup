package org.linkup.app.map

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * FIELD-MAP (`4e3dc1fd`): landscape Stages list clearance.
 *
 * The numbers matter, so they are asserted rather than described: portrait must stay exactly as it
 * shipped (no visual regression on the phone everyone already uses), and landscape must add at least
 * the height of the floating bottom bar so the last Stages row can be scrolled clear of it.
 */
class StagesListInsetsTest {

    @Test
    fun portraitIsUnchanged() {
        assertEquals(20, StagesListInsets.scrollBottomPaddingDp(landscape = false))
        assertEquals(StagesListInsets.PORTRAIT_BOTTOM_DP, StagesListInsets.scrollBottomPaddingDp(landscape = false))
    }

    @Test
    fun landscapeClearsTheBottomBar() {
        val landscape = StagesListInsets.scrollBottomPaddingDp(landscape = true)
        assertEquals(96, landscape)
        // The whole point: the extra padding must be at least the bar it has to clear.
        assertTrue(
            "landscape padding $landscape dp must exceed portrait 20 dp by the bar clearance " +
                "${StagesListInsets.BOTTOM_BAR_CLEARANCE_DP} dp",
            landscape - StagesListInsets.PORTRAIT_BOTTOM_DP >= StagesListInsets.BOTTOM_BAR_CLEARANCE_DP,
        )
    }

    @Test
    fun landscapePaddingIsStrictlyLargerThanPortrait() {
        assertTrue(
            StagesListInsets.scrollBottomPaddingDp(landscape = true) >
                StagesListInsets.scrollBottomPaddingDp(landscape = false),
        )
    }
}
