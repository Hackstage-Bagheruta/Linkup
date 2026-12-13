import CoreGraphics

/// FIELD-MAP (`4e3dc1fd`), iOS half — bottom clearance for the Stages list, mirroring Android
/// `android/app/src/main/java/org/linkup/app/map/StagesListInsets.kt` (d01b03c) so one policy serves both
/// platforms instead of a number buried in a modifier.
///
/// Why a type instead of the previous inline `.padding(.vertical, LUSpacing.s)` (`BroadcastsView.swift:126`,
/// 8 pt): in landscape the phone is roughly a third as tall, the Up-Next ticker and the List|Map picker keep
/// their height, and what is left of the viewport is short enough that the last Stages card needs more than the
/// portrait padding to be scrolled fully clear of the bottom bar — the same report that produced the Android
/// policy ("the landscape Stages list is cut off by the bottom nav").
///
/// The numbers are shared with Android on purpose: portrait 20, landscape 20 + 76 clearance = 96.
///
/// **The landscape number still needs a look on a real device.** iOS insets tab content by the tab bar's safe
/// area automatically, so unlike Android this padding is breathing room rather than the only thing keeping the
/// last row visible; if 96 pt leaves too large a gap (or is still not enough on an iPhone SE in landscape), change
/// `bottomBarClearance` here *and* `BOTTOM_BAR_CLEARANCE_DP` in `StagesListInsets.kt` together — `StagesListInsetsTests`
/// pins both values so half a change fails.
enum StagesListInsets {

    /// Scroll-content bottom padding in portrait (Android `PORTRAIT_BOTTOM_DP = 20`).
    static let portraitBottom: CGFloat = 20

    /// Extra clearance for the bottom bar in landscape (Android `BOTTOM_BAR_CLEARANCE_DP = 76`).
    static let bottomBarClearance: CGFloat = 76

    /// Bottom padding for the Stages scroll content: portrait keeps the plain padding, landscape adds the bar
    /// clearance. `landscape` is `verticalSizeClass == .compact` on every iPhone.
    static func scrollBottomPadding(landscape: Bool) -> CGFloat {
        landscape ? portraitBottom + bottomBarClearance : portraitBottom
    }

    /// Coordinate-space name of the Stages scroll view. Row frames are measured in it, so the top visible row
    /// (`MainTabState.topVisibleRowId`) is what gets persisted for the next launch.
    static let scrollSpace = "linkup.stages.scroll"
}
