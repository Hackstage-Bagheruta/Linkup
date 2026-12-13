import CoreGraphics
import Foundation

/// FIELD-MAP (`4e3dc1fd`), iOS half — the tab state that must survive a rotation, a scene discard and a cold
/// relaunch.
///
/// Mirrors Android `android/app/src/main/java/org/linkup/app/ui/MainTabState.kt` + `MainTabStateCodec`
/// (d01b03c) field for field, including the persisted key names, so both platforms agree on *what* is restored:
///  - the selected tab (0 Radar, 1 Conversations, 2 Stages — the same indices as Android `TAB_*`),
///  - the Stages List|Map sub-mode,
///  - where the Stages list was scrolled to.
///
/// What iOS got wrong before this file: `AppState.selectedTab` (`ios/LinkUp/AppState.swift:387`) and
/// `BroadcastsView.viewMode` (`ios/LinkUp/Views/BroadcastsView.swift:12`) lived in memory only — nothing was
/// written to `UserDefaults`/`@SceneStorage`, so a scene discard or a cold relaunch always dropped the user on
/// Radar in Stages list mode at the top of the list, and switching Stages List→Map→List destroyed the
/// `ScrollView` (`BroadcastsView.swift:33-40`) and lost the offset even without leaving the app.
///
/// One deliberate difference, documented rather than hidden: the iOS 16 deployment target cannot set a pixel
/// scroll offset, so the *restore mechanism* on iOS is the id of the top visible Stages row
/// (`stagesScrollAnchorId`, its own key). `stagesScrollY` is still written so both platforms describe the same
/// state, and a future `onScrollGeometryChange` (iOS 18) can use it directly. No wire format and no existing
/// key changed: these four keys are new app-local `UserDefaults` entries.
struct MainTabState: Equatable, Sendable {

    /// Tab indices are part of the saved-state contract: same order as Android `MainTabState.TAB_*`.
    static let tabRadar = 0
    static let tabConversations = 1
    static let tabStages = 2

    /// Instance-state keys. These are part of the saved-state contract: do not rename.
    static let keyActiveTab = "linkup.main.active_tab"
    static let keyStagesMapMode = "linkup.main.stages_map_mode"
    static let keyStagesScrollY = "linkup.main.stages_scroll_y"
    /// iOS restore mechanism (see the type doc): id of the top visible Stages row.
    static let keyStagesScrollAnchor = "linkup.main.stages_scroll_anchor"

    /// Every key this state writes, in a stable order — the store reads exactly these.
    static let persistedKeys = [keyActiveTab, keyStagesMapMode, keyStagesScrollY, keyStagesScrollAnchor]

    var activeTab: Int
    var stagesMapMode: Bool
    var stagesScrollY: Int
    var stagesScrollAnchorId: String?

    /// First launch: Radar, list mode, top of the list. Identical to Android `MainTabState.DEFAULT`.
    static let `default` = MainTabState(
        activeTab: tabRadar,
        stagesMapMode: false,
        stagesScrollY: 0,
        stagesScrollAnchorId: nil
    )

    init(
        activeTab: Int = MainTabState.tabRadar,
        stagesMapMode: Bool = false,
        stagesScrollY: Int = 0,
        stagesScrollAnchorId: String? = nil
    ) {
        self.activeTab = activeTab
        self.stagesMapMode = stagesMapMode
        self.stagesScrollY = stagesScrollY
        self.stagesScrollAnchorId = stagesScrollAnchorId
    }

    /// Android parity (`MainTabState.scrollToRestore`): only the Stages tab restores a list offset, never negative.
    func scrollToRestore() -> Int {
        activeTab == MainTabState.tabStages ? max(0, stagesScrollY) : 0
    }

    /// The Stages row to scroll back to, or nil when restoring it would be wrong: another tab is selected, the
    /// Stages *map* is showing rather than the list, or nothing was recorded.
    var scrollAnchorToRestore: String? {
        guard activeTab == MainTabState.tabStages, !stagesMapMode else { return nil }
        guard let id = stagesScrollAnchorId, !id.isEmpty else { return nil }
        return id
    }

    /// Pure policy for "which Stages row is at the top of the viewport".
    ///
    /// `frames` are the row rectangles measured in the scroll view's own coordinate space, so `minY == 0` is the
    /// top edge of the viewport and rows scrolled off the top are negative. The top row is the one with the
    /// smallest `minY` among rows that still reach the viewport (`maxY > 0`) — i.e. the row straddling the top
    /// edge when the list is mid-scroll, and the first row when it is at the top.
    static func topVisibleRowId(_ frames: [String: CGRect]) -> String? {
        var bestId: String?
        var bestMinY: CGFloat = 0
        for (id, frame) in frames where frame.maxY > 0 {
            if bestId == nil || frame.minY < bestMinY {
                bestId = id
                bestMinY = frame.minY
            }
        }
        return bestId
    }
}

/// Stages tab sub-mode. Raw values are the picker labels, unchanged from the enum that used to live inside
/// `BroadcastsView`; the *state* now lives in `AppState.stagesMapMode` (Android `MainTabState.stagesMapMode`).
enum StagesViewMode: String, CaseIterable, Identifiable, Sendable {
    case list = "List"
    case map = "Map"

    var id: String { rawValue }

    /// The sub-mode as the persisted flag.
    var isMapMode: Bool { self == .map }
}

/// Android parity codec (`MainTabStateCodec`): a string map in and out, tolerant of a missing bundle, an
/// out-of-range tab written by an older build, and a stale sub-mode / scroll left behind on the wrong tab.
/// Absent keys are Android's nulls.
enum MainTabStateCodec {

    static func toMap(_ state: MainTabState) -> [String: String] {
        var map: [String: String] = [
            MainTabState.keyActiveTab: String(state.activeTab),
            MainTabState.keyStagesMapMode: state.stagesMapMode ? "true" : "false",
            MainTabState.keyStagesScrollY: String(state.stagesScrollY),
        ]
        if let anchor = state.stagesScrollAnchorId, !anchor.isEmpty {
            map[MainTabState.keyStagesScrollAnchor] = anchor
        }
        return map
    }

    /// Invariants (the same three Android enforces): the tab is always one of the three real tabs, the map
    /// sub-mode can only be on while the Stages tab is selected, and a scroll offset is never negative.
    static func fromMap(_ values: [String: String]) -> MainTabState {
        let tab = trimmedText(values[MainTabState.keyActiveTab])
            .flatMap { Int($0) }
            .map { min(max($0, MainTabState.tabRadar), MainTabState.tabStages) }
            ?? MainTabState.default.activeTab
        let mapMode = trimmedText(values[MainTabState.keyStagesMapMode])?.lowercased() == "true"
        let scrollY = trimmedText(values[MainTabState.keyStagesScrollY])
            .flatMap { Int($0) }
            .map { max(0, $0) }
            ?? 0
        let anchor = trimmedText(values[MainTabState.keyStagesScrollAnchor])
        let isStages = tab == MainTabState.tabStages
        return MainTabState(
            activeTab: tab,
            stagesMapMode: mapMode && isStages,
            stagesScrollY: isStages ? scrollY : 0,
            stagesScrollAnchorId: (isStages && !(anchor?.isEmpty ?? true)) ? anchor : nil
        )
    }

    /// Whitespace-trimmed, empty-as-nil view of one saved value (Android `.trim()`, blank string tolerated).
    private static func trimmedText(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

extension AppTab {

    /// Saved-state index (Android `MainTabState.TAB_*`).
    var mainTabIndex: Int {
        switch self {
        case .radar: return MainTabState.tabRadar
        case .conversations: return MainTabState.tabConversations
        case .stages: return MainTabState.tabStages
        }
    }

    /// Inverse of `mainTabIndex`. An index this build does not know falls back to Radar instead of trapping, which
    /// is what Android's `coerceIn` achieves on its side.
    init(mainTabIndex: Int) {
        switch mainTabIndex {
        case MainTabState.tabConversations: self = .conversations
        case MainTabState.tabStages: self = .stages
        default: self = .radar
        }
    }
}
