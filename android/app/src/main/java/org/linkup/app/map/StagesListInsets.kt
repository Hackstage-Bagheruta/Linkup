package org.linkup.app.map

/**
 * FIELD-MAP (`4e3dc1fd`), Android half: bottom clearance for the Stages list.
 *
 * The Stages list lives in `mainScrollView`, whose viewport ends flush against the floating
 * `bottomNavWrapper` pill. In portrait the tab content is tall enough that the last card can be
 * scrolled fully above the pill with the existing 20 dp of inner padding. In landscape the window is
 * roughly a third as tall, the pill keeps its full height (48 dp buttons + wrapper padding), and the
 * remaining viewport is short enough that the last Stages row sits under the pill — reported as "the
 * landscape Stages list is cut off by the bottom nav".
 *
 * The rule is expressed here, as a pure function, so the exact numbers are unit-tested instead of
 * being buried in a `dp(...)` call in `buildRootUi()`.
 */
internal object StagesListInsets {

    /** Scroll-content bottom padding in portrait: unchanged from the pre-FIELD-MAP layout. */
    const val PORTRAIT_BOTTOM_DP = 20

    /**
     * Height the floating bottom bar occupies inside the layout: 48 dp button minimum + 8 dp top and
     * 10 dp bottom wrapper padding + 4 dp pill padding ≈ 70 dp, rounded up to 76 dp so the last row
     * clears the pill with a little breathing room rather than touching it.
     */
    const val BOTTOM_BAR_CLEARANCE_DP = 76

    fun scrollBottomPaddingDp(landscape: Boolean): Int =
        if (landscape) PORTRAIT_BOTTOM_DP + BOTTOM_BAR_CLEARANCE_DP else PORTRAIT_BOTTOM_DP
}
