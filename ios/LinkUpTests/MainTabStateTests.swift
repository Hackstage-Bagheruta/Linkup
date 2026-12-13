import CoreGraphics
import Foundation
import XCTest
@testable import LinkUp

/// FIELD-MAP (`4e3dc1fd`), iOS half — tab state across a rotation, a scene discard and a cold relaunch.
///
/// The codec tests are pure (no app object). The three round-trip tests build a real `AppState` over a scratch
/// `UserDefaults` suite, change the tab/sub-mode/scroll anchor, then build a SECOND `AppState` over the same
/// suite — which is exactly what a relaunch does — and check what came back. Android has the same contract in
/// `MainTabStateTest.kt` (d01b03c); the key names and the tab indices are shared on purpose.
///
/// Status: **UNRUN**. There is no Swift toolchain on the machine this was written on, so none of this has been
/// compiled or executed. Run it on a Mac with:
///
///     cd ios && xcodegen generate && \
///     xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
///         -only-testing:LinkUpTests/MainTabStateTests
@MainActor
final class MainTabStateTests: XCTestCase {

    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults().removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    private func makeDefaults(_ label: String) throws -> UserDefaults {
        let suiteName = "org.linkup.tests.fieldmap.\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suiteNames.append(suiteName)
        return defaults
    }

    private func makeApp(_ defaults: UserDefaults) -> AppState {
        AppState(userDefaults: defaults, deviceKeyStore: DeviceKeyStore())
    }

    // MARK: - Key contract (shared with Android)

    func testKeyNamesAndTabIndicesMatchAndroid() {
        // Android MainTabState: TAB_RADAR = 0, TAB_CONVERSATIONS = 1, TAB_STAGES = 2.
        XCTAssertEqual(MainTabState.tabRadar, 0)
        XCTAssertEqual(MainTabState.tabConversations, 1)
        XCTAssertEqual(MainTabState.tabStages, 2)
        XCTAssertEqual(MainTabState.keyActiveTab, "linkup.main.active_tab")
        XCTAssertEqual(MainTabState.keyStagesMapMode, "linkup.main.stages_map_mode")
        XCTAssertEqual(MainTabState.keyStagesScrollY, "linkup.main.stages_scroll_y")
        XCTAssertEqual(MainTabState.keyStagesScrollAnchor, "linkup.main.stages_scroll_anchor")
        XCTAssertEqual(
            MainTabState.persistedKeys,
            [
                MainTabState.keyActiveTab,
                MainTabState.keyStagesMapMode,
                MainTabState.keyStagesScrollY,
                MainTabState.keyStagesScrollAnchor,
            ]
        )
    }

    // MARK: - Codec

    func testCodecRoundTripsEveryField() {
        let state = MainTabState(
            activeTab: MainTabState.tabStages,
            stagesMapMode: true,
            stagesScrollY: 0,
            stagesScrollAnchorId: "Main Stage"
        )
        XCTAssertEqual(MainTabStateCodec.fromMap(MainTabStateCodec.toMap(state)), state)
    }

    func testCodecDefaultsOnAnEmptyBundle() {
        XCTAssertEqual(MainTabStateCodec.fromMap([:]), MainTabState.default)
        XCTAssertEqual(MainTabState.default.activeTab, MainTabState.tabRadar)
        XCTAssertFalse(MainTabState.default.stagesMapMode)
        XCTAssertNil(MainTabState.default.stagesScrollAnchorId)
    }

    /// Android `coerceIn(TAB_RADAR, TAB_STAGES)`: an index written by an older/other build never traps and never
    /// lands the user on a tab this build does not have.
    func testOutOfRangeTabIsClamped() {
        for raw in ["-3", "7", "99"] {
            let tab = MainTabStateCodec.fromMap([MainTabState.keyActiveTab: raw]).activeTab
            XCTAssertTrue(
                (MainTabState.tabRadar...MainTabState.tabStages).contains(tab),
                "tab \(raw) decoded to \(tab)"
            )
        }
        XCTAssertEqual(MainTabStateCodec.fromMap([MainTabState.keyActiveTab: "-3"]).activeTab, MainTabState.tabRadar)
        XCTAssertEqual(MainTabStateCodec.fromMap([MainTabState.keyActiveTab: "99"]).activeTab, MainTabState.tabStages)
        XCTAssertEqual(MainTabStateCodec.fromMap([MainTabState.keyActiveTab: " 2 "]).activeTab, MainTabState.tabStages)
        XCTAssertEqual(MainTabStateCodec.fromMap([MainTabState.keyActiveTab: "garbage"]).activeTab, MainTabState.tabRadar)
    }

    /// Invariant: the Stages map sub-mode can only be on while the Stages tab is selected.
    func testMapModeIsDroppedOnAnotherTab() {
        let state = MainTabStateCodec.fromMap([
            MainTabState.keyActiveTab: "0",
            MainTabState.keyStagesMapMode: "true",
        ])
        XCTAssertEqual(state.activeTab, MainTabState.tabRadar)
        XCTAssertFalse(state.stagesMapMode)
        XCTAssertNil(state.scrollAnchorToRestore)
    }

    func testMapModeAcceptsTheAndroidSpellings() {
        for raw in ["true", "True", " TRUE "] {
            let state = MainTabStateCodec.fromMap([
                MainTabState.keyActiveTab: "2",
                MainTabState.keyStagesMapMode: raw,
            ])
            XCTAssertTrue(state.stagesMapMode, "map mode flag \(raw)")
        }
        for raw in ["false", "", "yes", "1"] {
            let state = MainTabStateCodec.fromMap([
                MainTabState.keyActiveTab: "2",
                MainTabState.keyStagesMapMode: raw,
            ])
            XCTAssertFalse(state.stagesMapMode, "map mode flag \(raw)")
        }
    }

    func testScrollIsNeverNegativeAndOnlyOnStages() {
        XCTAssertEqual(MainTabStateCodec.fromMap([MainTabState.keyStagesScrollY: "-120"]).stagesScrollY, 0)
        let otherTab = MainTabStateCodec.fromMap([
            MainTabState.keyActiveTab: "0",
            MainTabState.keyStagesScrollY: "480",
        ])
        XCTAssertEqual(otherTab.stagesScrollY, 0, "a scroll offset recorded on Stages must not follow another tab")
        XCTAssertEqual(otherTab.scrollToRestore(), 0)
        let stages = MainTabState(activeTab: MainTabState.tabStages, stagesScrollY: 480)
        XCTAssertEqual(stages.scrollToRestore(), 480)
    }

    func testAnchorIsDroppedWhenItCannotApply() {
        let onMap = MainTabState(
            activeTab: MainTabState.tabStages,
            stagesMapMode: true,
            stagesScrollAnchorId: "Main Stage"
        )
        XCTAssertNil(onMap.scrollAnchorToRestore, "the list is not showing, so there is nothing to scroll")

        let blank = MainTabState(activeTab: MainTabState.tabStages, stagesScrollAnchorId: "   ")
        XCTAssertNil(MainTabStateCodec.fromMap(MainTabStateCodec.toMap(blank)).stagesScrollAnchorId)

        let onStages = MainTabState(activeTab: MainTabState.tabStages, stagesScrollAnchorId: "Garden Stage")
        XCTAssertEqual(onStages.scrollAnchorToRestore, "Garden Stage")
    }

    // MARK: - Tab index bridge

    func testAppTabIndexBridgeIsSymmetric() {
        for tab in [AppTab.radar, AppTab.conversations, AppTab.stages] {
            XCTAssertEqual(AppTab(mainTabIndex: tab.mainTabIndex), tab)
        }
        XCTAssertEqual(AppTab.radar.mainTabIndex, MainTabState.tabRadar)
        XCTAssertEqual(AppTab.conversations.mainTabIndex, MainTabState.tabConversations)
        XCTAssertEqual(AppTab.stages.mainTabIndex, MainTabState.tabStages)
        XCTAssertEqual(AppTab(mainTabIndex: 42), .radar)
    }

    // MARK: - Top visible row (the iOS scroll anchor)

    func testTopVisibleRowFollowsTheViewport() {
        // Rows 0..., viewport top edge is y = 0 in the named space.
        let atTop: [String: CGRect] = [
            "A": CGRect(x: 0, y: 0, width: 300, height: 100),
            "B": CGRect(x: 0, y: 100, width: 300, height: 100),
            "C": CGRect(x: 0, y: 200, width: 300, height: 100),
        ]
        XCTAssertEqual(MainTabState.topVisibleRowId(atTop), "A")

        // Scrolled by 150: B straddles the top edge, A is gone.
        let midScroll: [String: CGRect] = [
            "A": CGRect(x: 0, y: -150, width: 300, height: 100),
            "B": CGRect(x: 0, y: -50, width: 300, height: 100),
            "C": CGRect(x: 0, y: 50, width: 300, height: 100),
        ]
        XCTAssertEqual(MainTabState.topVisibleRowId(midScroll), "B")

        // Exactly at a boundary: the next row starts at 0, the previous one ends at 0 (maxY > 0 excludes it).
        let boundary: [String: CGRect] = [
            "A": CGRect(x: 0, y: -100, width: 300, height: 100),
            "B": CGRect(x: 0, y: 0, width: 300, height: 100),
        ]
        XCTAssertEqual(MainTabState.topVisibleRowId(boundary), "B")

        XCTAssertNil(MainTabState.topVisibleRowId([:]))
    }

    // MARK: - Round trip through UserDefaults (what a relaunch does)

    func testSelectedTabSurvivesARelaunch() throws {
        let defaults = try makeDefaults("tab")
        let first = makeApp(defaults)
        XCTAssertEqual(first.selectedTab, .radar, "first launch starts on Radar")

        first.selectedTab = .conversations

        let second = makeApp(defaults)
        XCTAssertEqual(second.selectedTab, .conversations)
    }

    func testStagesSubModeAndScrollSurviveARelaunch() throws {
        let defaults = try makeDefaults("stages")
        let first = makeApp(defaults)
        first.selectedTab = .stages
        first.setStagesMapMode(false)
        first.setStagesScrollAnchor("Garden Stage")

        let second = makeApp(defaults)
        XCTAssertEqual(second.selectedTab, .stages)
        XCTAssertFalse(second.stagesMapMode)
        XCTAssertEqual(second.stagesScrollAnchorStageId, "Garden Stage")
        XCTAssertEqual(second.mainTabState.scrollAnchorToRestore, "Garden Stage")

        // Map mode is restored too, and then there is no list to scroll.
        second.setStagesMapMode(true)
        let third = makeApp(defaults)
        XCTAssertTrue(third.stagesMapMode)
        XCTAssertNil(third.mainTabState.scrollAnchorToRestore)
    }

    func testRestoreDoesNotWriteTheDefaultsBackOverASavedState() throws {
        let defaults = try makeDefaults("no-clobber")
        let first = makeApp(defaults)
        first.selectedTab = .stages
        first.setStagesMapMode(true)
        let storedBefore = defaults.string(forKey: MainTabState.keyStagesMapMode)

        // Restoring runs while the AppState is built; the didSet observers must be muted so the not-yet-restored
        // defaults (map mode false, no anchor) are never written over the saved values.
        let second = makeApp(defaults)
        XCTAssertTrue(second.stagesMapMode)
        XCTAssertEqual(defaults.string(forKey: MainTabState.keyStagesMapMode), storedBefore)
        XCTAssertEqual(defaults.string(forKey: MainTabState.keyActiveTab), "2")
    }

    func testPersistWritesAllFourKeys() throws {
        let defaults = try makeDefaults("keys")
        let app = makeApp(defaults)
        app.selectedTab = .stages
        app.setStagesScrollAnchor("Main Stage")

        XCTAssertEqual(defaults.string(forKey: MainTabState.keyActiveTab), "2")
        XCTAssertEqual(defaults.string(forKey: MainTabState.keyStagesMapMode), "false")
        XCTAssertEqual(defaults.string(forKey: MainTabState.keyStagesScrollY), "0")
        XCTAssertEqual(defaults.string(forKey: MainTabState.keyStagesScrollAnchor), "Main Stage")

        // Clearing the anchor removes it from the saved state instead of leaving a stale row id behind.
        app.setStagesScrollAnchor(nil)
        XCTAssertNil(defaults.string(forKey: MainTabState.keyStagesScrollAnchor))
    }

    func testBackgroundingFlushesTheCurrentTab() throws {
        let defaults = try makeDefaults("background")
        let app = makeApp(defaults)
        app.selectedTab = .conversations
        defaults.removeObject(forKey: MainTabState.keyActiveTab)

        app.setAppActive(false)

        XCTAssertEqual(defaults.string(forKey: MainTabState.keyActiveTab), "1")
    }
}
