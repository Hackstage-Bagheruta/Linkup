import AVFoundation
import CoreBluetooth
import CoreLocation
import XCTest
@testable import LinkUp

/// P1 permission onboarding, iOS half (task 11a6cd45, audit be1b09e0 §3 matrix / §5 acceptance criteria).
///
/// Everything asserted here is pure logic — the first-run order, the limited-mode capability set, the
/// status→UI mapping, the persisted upgrade path, and the shared copy/Settings routes. No CoreBluetooth,
/// camera or notification manager is created and no OS prompt can appear from a test.
final class PermissionOnboardingTests: XCTestCase {

    // MARK: - §5.1 two-step first run

    func testStepOneIsAlwaysUsername() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: true, bluetoothStepAnswered: false), .username)
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: true, bluetoothStepAnswered: true), .username,
                       "an answered step 2 never skips username onboarding")
    }

    func testStepTwoIsTheSingleBluetoothExplainer() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, bluetoothStepAnswered: false), .bluetooth)
    }

    func testDoneOnlyAfterTheBluetoothAnswer() {
        XCTAssertEqual(FirstRunSequencer.step(needsUsername: false, bluetoothStepAnswered: true), .done)
    }

    /// The sequencer takes no permission status at all: the first run cannot wait on, or be pre-empted by, an
    /// OS prompt (that was the audit's iOS defect: the Bluetooth prompt fired over step 1).
    func testFirstRunNeverReadsAPermissionStatus() {
        let steps: [FirstRunStep] = [
            FirstRunSequencer.step(needsUsername: true, bluetoothStepAnswered: false),
            FirstRunSequencer.step(needsUsername: false, bluetoothStepAnswered: false),
            FirstRunSequencer.step(needsUsername: false, bluetoothStepAnswered: true),
        ]
        XCTAssertEqual(steps, [.username, .bluetooth, .done], "exactly two steps, in this order, always")
    }

    /// Optional permissions are just-in-time: they have no first-run step to reach.
    func testNoOptionalPermissionHasAFirstRunStep() {
        let optional: [PermissionKind] = [.camera, .location, .notifications]
        for kind in optional {
            XCTAssertNotNil(PermissionCopy.fallbackHint(for: kind),
                            "\(kind.rawValue) must have a fallback: it is never part of the first run")
        }
    }

    // MARK: - §5.3 / §5.4 Limited Read-Only Mode and persistence

    func testLimitedModeKeepsTheReadOnlySurfaces() {
        let limited = LimitedMode.capabilities(isLimited: true)
        XCTAssertFalse(limited.canFindFriends)
        XCTAssertFalse(limited.canSendMessages)
        XCTAssertFalse(limited.canReceiveLiveAlerts)
        XCTAssertTrue(limited.canReadCachedContent, "stages, saved chats and the offline map keep working")
        XCTAssertTrue(limited.canShowOwnQR, "a friend can still pair by scanning my QR")

        let full = LimitedMode.capabilities(isLimited: false)
        XCTAssertTrue(full.canFindFriends)
        XCTAssertTrue(full.canSendMessages)
        XCTAssertTrue(full.canReceiveLiveAlerts)
        XCTAssertTrue(full.canReadCachedContent)
        XCTAssertTrue(full.canShowOwnQR)
    }

    func testFreshInstallMustAnswerStepTwo() {
        let state = BluetoothOnboardingDefaults.initialState(usernameChosen: false, storedAnswered: nil,
                                                             storedEnabled: nil)
        XCTAssertFalse(state.answered)
        XCTAssertFalse(state.enabled, "the transport must not start before the user says so")
    }

    func testNotNowIsHonouredAcrossLaunches() {
        let state = BluetoothOnboardingDefaults.initialState(usernameChosen: true, storedAnswered: true,
                                                             storedEnabled: false)
        XCTAssertTrue(state.answered)
        XCTAssertFalse(state.enabled, "a stored \"Not now\" is never upgraded into an enabled transport")
    }

    func testUpgradeFromABuildWithoutStepTwoKeepsBluetoothOn() {
        // Username was chosen by an older build (BLE already ran), and this build has no stored answer yet.
        let state = BluetoothOnboardingDefaults.initialState(usernameChosen: true, storedAnswered: nil,
                                                             storedEnabled: nil)
        XCTAssertTrue(state.answered, "an upgrade must not re-open onboarding")
        XCTAssertTrue(state.enabled, "an upgrade must not silently drop a working install to Limited Mode")
    }

    // MARK: - Status → UI mapping (§3 decision matrix, §5.4 restricted handling)

    func testGuidanceForEveryOutcome() {
        XCTAssertEqual(PermissionGuidance.uiState(for: .notDetermined), .ask)
        XCTAssertEqual(PermissionGuidance.uiState(for: .granted), .active)
        XCTAssertEqual(PermissionGuidance.uiState(for: .denied), .needsSettings)
        XCTAssertEqual(PermissionGuidance.uiState(for: .restricted), .blocked)

        XCTAssertTrue(PermissionGuidance.needsSystemPrompt(for: .notDetermined))
        XCTAssertFalse(PermissionGuidance.needsSystemPrompt(for: .denied))

        XCTAssertTrue(PermissionGuidance.canOpenSettings(for: .denied))
        XCTAssertFalse(PermissionGuidance.canOpenSettings(for: .restricted),
                       "Settings cannot lift Screen Time / MDM: never promise it")
        XCTAssertFalse(PermissionGuidance.canOpenSettings(for: .granted))
        XCTAssertFalse(PermissionGuidance.canOpenSettings(for: .notDetermined))
    }

    func testBluetoothOutcomeFromAvailability() {
        XCTAssertEqual(PermissionOutcome.from(bluetooth: .available), .granted)
        XCTAssertEqual(PermissionOutcome.from(bluetooth: .permissionDenied), .denied)
        XCTAssertEqual(PermissionOutcome.from(bluetooth: .unsupported), .restricted)
        XCTAssertEqual(PermissionOutcome.from(bluetooth: .poweredOff), .notDetermined)
        XCTAssertEqual(PermissionOutcome.from(bluetooth: .starting), .notDetermined)
    }

    func testLocationOutcomeFromAuthorizationStatus() {
        XCTAssertEqual(PermissionOutcome.from(location: .notDetermined), .notDetermined)
        XCTAssertEqual(PermissionOutcome.from(location: .authorizedWhenInUse), .granted)
        XCTAssertEqual(PermissionOutcome.from(location: .authorizedAlways), .granted)
        XCTAssertEqual(PermissionOutcome.from(location: .denied), .denied)
        XCTAssertEqual(PermissionOutcome.from(location: .restricted), .restricted)
    }

    func testCameraOutcomeFromAuthorizationStatus() {
        XCTAssertEqual(PermissionOutcome.from(camera: .notDetermined), .notDetermined)
        XCTAssertEqual(PermissionOutcome.from(camera: .authorized), .granted)
        XCTAssertEqual(PermissionOutcome.from(camera: .denied), .denied)
        XCTAssertEqual(PermissionOutcome.from(camera: .restricted), .restricted)
    }

    func testNotificationOutcomeFromAuthorizationStatus() {
        XCTAssertEqual(PermissionOutcome.from(notifications: .notDetermined), .notDetermined)
        XCTAssertEqual(PermissionOutcome.from(notifications: .authorized), .granted)
        XCTAssertEqual(PermissionOutcome.from(notifications: .denied), .denied)
    }

    // MARK: - Shared copy (the strings the Android side mirrors)

    func testEveryPermissionHasCompleteCopy() {
        for kind in PermissionKind.allCases {
            let rationale = PermissionCopy.rationale(for: kind)
            XCTAssertFalse(rationale.title.isEmpty, "\(kind.rawValue) rationale title")
            XCTAssertFalse(rationale.body.isEmpty, "\(kind.rawValue) rationale body")
            let denied = PermissionCopy.deniedHint(for: kind)
            XCTAssertFalse(denied.title.isEmpty, "\(kind.rawValue) denied title")
            XCTAssertFalse(denied.body.isEmpty, "\(kind.rawValue) denied body")
            let restricted = PermissionCopy.restrictedHint(for: kind)
            XCTAssertFalse(restricted.title.isEmpty, "\(kind.rawValue) restricted title")
            XCTAssertFalse(restricted.body.isEmpty, "\(kind.rawValue) restricted body")
            XCTAssertFalse(PermissionCopy.askActionTitle(for: kind).isEmpty, "\(kind.rawValue) ask action")
        }
    }

    /// Pinned verbatim: the Android port must be able to copy these strings word for word (audit §3 rationale).
    func testStepTwoAndRationaleCopyIsPinned() {
        XCTAssertEqual(PermissionCopy.bluetoothStepPrimary, "Enable Bluetooth")
        XCTAssertEqual(PermissionCopy.bluetoothStepSecondary, "Not now")
        XCTAssertEqual(PermissionCopy.openSettings, "Open Settings")
        XCTAssertEqual(
            PermissionCopy.bluetoothStepBody,
            "LinkUp connects directly to nearby phones over Bluetooth so you can find friends, chat, and receive official alerts with no cell signal or Wi-Fi."
        )
        XCTAssertEqual(
            PermissionCopy.rationale(for: .camera).body,
            "LinkUp uses the camera only to scan a friend's LinkUp code or an organizer key offline. Nothing is recorded or uploaded."
        )
        XCTAssertEqual(
            PermissionCopy.rationale(for: .location).body,
            "Use on-device GPS (works in Airplane Mode) to show your own dot on the offline festival map. Your location is never shared."
        )
        XCTAssertEqual(
            PermissionCopy.rationale(for: .notifications).body,
            "Get notified offline when organizers send an official festival alert or when a friend's message arrives."
        )
    }

    /// A restricted permission never points at Settings; a denied one always does.
    func testRestrictedCopyDoesNotPromiseSettings() {
        for kind in PermissionKind.allCases {
            let restricted = PermissionCopy.restrictedHint(for: kind)
            XCTAssertFalse(restricted.body.contains("Settings"),
                           "\(kind.rawValue): Settings cannot lift a device restriction")
        }
    }

    func testBannerActionDependsOnTheOutcome() {
        XCTAssertEqual(PermissionCopy.bluetoothBannerAction(for: .notDetermined), "Enable Bluetooth")
        XCTAssertEqual(PermissionCopy.bluetoothBannerAction(for: .denied), "Open Settings")
        XCTAssertNil(PermissionCopy.bluetoothBannerAction(for: .restricted),
                     "a restriction has no route: offering a button would be a dead end")
        XCTAssertNil(PermissionCopy.bluetoothBannerAction(for: .granted))
    }

    // MARK: - Settings routes (§3 "Settings Route" column)

    func testSettingsRoutes() {
        XCTAssertFalse(PermissionSettingsLink.urlString(for: .notifications).isEmpty)
        XCTAssertFalse(PermissionSettingsLink.urlString(for: .bluetooth).isEmpty)
        XCTAssertFalse(PermissionSettingsLink.urlString(for: .camera).isEmpty)
        XCTAssertFalse(PermissionSettingsLink.urlString(for: .location).isEmpty)
        // Notifications use the OS notifications pane; everything else the app's own pane.
        XCTAssertEqual(PermissionSettingsLink.urlString(for: .camera),
                       PermissionSettingsLink.urlString(for: .location))
        XCTAssertEqual(PermissionSettingsLink.urlString(for: .bluetooth),
                       PermissionSettingsLink.urlString(for: .camera))
        XCTAssertNotEqual(PermissionSettingsLink.urlString(for: .notifications),
                          PermissionSettingsLink.urlString(for: .camera),
                          "iOS has a dedicated notifications pane; use it")
    }

    // MARK: - AppState wiring (persisted, no transport under test)

    @MainActor
    private func makeState(_ label: String) -> (AppState, UserDefaults, String) {
        let name = "PermissionOnboardingTests-\(label)-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (AppState(userDefaults: defaults), defaults, name)
    }

    @MainActor
    func testFreshInstallShowsStepOneThenStepTwoThenDone() {
        let (state, defaults, name) = makeState("fresh")
        defer { defaults.removePersistentDomain(forName: name) }

        XCTAssertEqual(state.firstRunStep, .username, "step 1: username, no permission involved")
        XCTAssertTrue(state.limitedMode, "nothing is enabled before the user answers")

        XCTAssertEqual(state.completeUsernameOnboarding("Ana"), .success("Ana"))
        XCTAssertEqual(state.firstRunStep, .bluetooth, "step 2 is the single Bluetooth explainer")
        XCTAssertTrue(state.limitedMode, "still nothing enabled until the answer")

        state.completeBluetoothStep(enable: false)
        XCTAssertEqual(state.firstRunStep, .done)
        XCTAssertTrue(state.limitedMode, "\"Not now\" enters Limited Read-Only Mode")
        XCTAssertTrue(state.bluetoothStepAnswered)

        // Same answer on the next launch: no step again, still limited.
        let relaunched = AppState(userDefaults: defaults)
        XCTAssertEqual(relaunched.firstRunStep, .done)
        XCTAssertTrue(relaunched.limitedMode)
    }

    @MainActor
    func testEnableBluetoothAnswersTheStepAndLeavesLimitedMode() {
        let (state, defaults, name) = makeState("enable")
        defer { defaults.removePersistentDomain(forName: name) }
        state.completeUsernameOnboarding("Bob")
        state.completeBluetoothStep(enable: true)
        XCTAssertEqual(state.firstRunStep, .done)
        XCTAssertFalse(state.limitedMode)
        XCTAssertTrue(AppState(userDefaults: defaults).bluetoothUserEnabled, "persisted")
    }

    @MainActor
    func testRadarCanEnableLaterFromLimitedMode() {
        let (state, defaults, name) = makeState("later")
        defer { defaults.removePersistentDomain(forName: name) }
        state.completeUsernameOnboarding("Cara")
        state.completeBluetoothStep(enable: false)
        XCTAssertTrue(state.limitedMode)
        state.enableBluetoothFromLimitedMode()
        XCTAssertFalse(state.limitedMode, "the radar banner is a route back, without leaving the screen")
        XCTAssertTrue(AppState(userDefaults: defaults).bluetoothUserEnabled, "persisted")
    }

    @MainActor
    func testUpgradeInstallKeepsBluetoothAndNeverSeesStepTwo() {
        let name = "PermissionOnboardingTests-upgrade-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        // An install from the previous build: username chosen, BLE already running, no step-2 answer stored.
        defaults.set(true, forKey: "linkup.usernameChosen.v1")
        defaults.set("Dana", forKey: "linkup.displayName.v1")

        let state = AppState(userDefaults: defaults)
        XCTAssertEqual(state.firstRunStep, .done, "no new step after an upgrade")
        XCTAssertFalse(state.limitedMode, "an upgrade never drops a working install to Limited Mode")
        XCTAssertTrue(defaults.bool(forKey: "linkup.permOnboarding.bluetoothAnswered.v1"),
                      "the answer is recorded so the step cannot appear later")
    }

    @MainActor
    func testBluetoothOutcomeFollowsAvailability() {
        let (state, defaults, name) = makeState("outcome")
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(state.bluetoothPermissionOutcome, .notDetermined)
        state.refreshBluetoothState(overrideState: .unauthorized)
        XCTAssertEqual(state.bluetoothPermissionOutcome, .denied)
        state.refreshBluetoothState(overrideState: .unsupported)
        XCTAssertEqual(state.bluetoothPermissionOutcome, .restricted)
        state.refreshBluetoothState(overrideState: .poweredOn)
        XCTAssertEqual(state.bluetoothPermissionOutcome, .granted)
    }
}
