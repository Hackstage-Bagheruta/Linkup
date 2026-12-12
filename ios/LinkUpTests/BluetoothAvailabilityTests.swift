import CoreBluetooth
import Foundation
import XCTest
@testable import LinkUp

final class BluetoothAvailabilityTests: XCTestCase {
    func testPoweredOffMessageAndSettingsAction() {
        let availability = BluetoothAvailability(cbState: .poweredOff)

        XCTAssertEqual(availability, .poweredOff)
        XCTAssertFalse(availability.isAvailable)
        XCTAssertTrue(availability.showsPersistentWarning)
        XCTAssertEqual(
            availability.warningMessage,
            "Bluetooth is off. Turn it on to find friends and send nearby messages."
        )
        XCTAssertTrue(availability.showsSettingsAction)
        XCTAssertEqual(availability.settingsActionTitle, "Open Settings")
        XCTAssertFalse(availability.settingsActionTitle.localizedCaseInsensitiveContains("turn on"))
        XCTAssertFalse(availability.settingsActionTitle.localizedCaseInsensitiveContains("enable"))
    }

    func testPoweredOffToPoweredOnClearsWarningImmediately() {
        let off = BluetoothAvailability(cbState: .poweredOff)
        XCTAssertTrue(off.showsPersistentWarning)

        let on = BluetoothAvailability(cbState: .poweredOn)
        XCTAssertEqual(on, .available)
        XCTAssertTrue(on.isAvailable)
        XCTAssertFalse(on.showsPersistentWarning)
        XCTAssertNil(on.warningMessage)
        XCTAssertFalse(on.showsSettingsAction)
    }

    func testUnauthorizedModeledSeparatelyAsPermissionDenied() throws {
        let denied = BluetoothAvailability(cbState: .unauthorized)

        XCTAssertEqual(denied, .permissionDenied)
        XCTAssertFalse(denied.isAvailable)
        XCTAssertTrue(denied.showsPersistentWarning)
        XCTAssertTrue(denied.showsSettingsAction)
        XCTAssertEqual(denied.settingsActionTitle, "Open Settings")

        let message = try XCTUnwrap(denied.warningMessage)
        XCTAssertNotEqual(message, BluetoothAvailability.poweredOff.warningMessage)
        XCTAssertFalse(message.contains("Bluetooth is off"))
        XCTAssertTrue(message.localizedCaseInsensitiveContains("permission"))
    }

    func testUnknownResettingAndUnsupportedDoNotShowBluetoothOffWarning() {
        let unknown = BluetoothAvailability(cbState: .unknown)
        XCTAssertEqual(unknown, .starting)
        XCTAssertFalse(unknown.showsPersistentWarning)
        XCTAssertNil(unknown.warningMessage)
        XCTAssertFalse(unknown.showsSettingsAction)

        let resetting = BluetoothAvailability(cbState: .resetting)
        XCTAssertEqual(resetting, .starting)
        XCTAssertFalse(resetting.showsPersistentWarning)
        XCTAssertNil(resetting.warningMessage)
        XCTAssertFalse(resetting.showsSettingsAction)

        let unsupported = BluetoothAvailability(cbState: .unsupported)
        XCTAssertEqual(unsupported, .unsupported)
        XCTAssertFalse(unsupported.showsPersistentWarning)
        XCTAssertFalse(unsupported.showsSettingsAction)
        XCTAssertNotEqual(unsupported.warningMessage, BluetoothAvailability.poweredOff.warningMessage)
    }

    func testCoordinatorForegroundReturnLifecycleWithoutBlockingDialogs() {
        var coordinator = BluetoothWarningCoordinator()
        XCTAssertEqual(coordinator.availability, .starting)
        XCTAssertFalse(coordinator.shouldShowBanner)
        XCTAssertFalse(coordinator.didShowBlockingDialog)
        XCTAssertEqual(coordinator.recheckCount, 0)

        coordinator.update(cbState: .poweredOff)
        XCTAssertTrue(coordinator.shouldShowBanner)
        XCTAssertEqual(
            coordinator.bannerMessage,
            "Bluetooth is off. Turn it on to find friends and send nearby messages."
        )
        XCTAssertFalse(coordinator.didShowBlockingDialog)

        // Returning from Settings with Bluetooth still off: rechecked, still unobtrusive, no blocking dialog.
        coordinator.handleForegroundReturn(currentState: .poweredOff)
        XCTAssertEqual(coordinator.recheckCount, 1)
        XCTAssertTrue(coordinator.shouldShowBanner)
        XCTAssertFalse(coordinator.didShowBlockingDialog)

        // Returning from Settings after enabling Bluetooth: warning clears immediately.
        coordinator.handleForegroundReturn(currentState: .poweredOn)
        XCTAssertEqual(coordinator.recheckCount, 2)
        XCTAssertEqual(coordinator.availability, .available)
        XCTAssertFalse(coordinator.shouldShowBanner)
        XCTAssertNil(coordinator.bannerMessage)
        XCTAssertFalse(coordinator.didShowBlockingDialog)

        // Permission denied -> powered off -> powered on across foreground returns.
        coordinator.update(cbState: .unauthorized)
        XCTAssertEqual(coordinator.availability, .permissionDenied)
        XCTAssertTrue(coordinator.shouldShowBanner)
        XCTAssertFalse(coordinator.didShowBlockingDialog)

        coordinator.handleForegroundReturn(currentState: .poweredOff)
        XCTAssertEqual(coordinator.recheckCount, 3)
        XCTAssertEqual(coordinator.availability, .poweredOff)
        XCTAssertTrue(coordinator.shouldShowBanner)
        XCTAssertFalse(coordinator.didShowBlockingDialog)

        coordinator.handleForegroundReturn(currentState: .poweredOn)
        XCTAssertEqual(coordinator.recheckCount, 4)
        XCTAssertEqual(coordinator.availability, .available)
        XCTAssertFalse(coordinator.shouldShowBanner)
        XCTAssertFalse(coordinator.didShowBlockingDialog)
    }

    @MainActor
    func testAppStateRefreshBluetoothStateTransitions() throws {
        let suite = "linkup.tests.btAvailability.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let appState = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil
        )
        XCTAssertEqual(appState.bluetoothAvailability, .starting)
        XCTAssertFalse(appState.blePoweredOn)

        appState.refreshBluetoothState(overrideState: .poweredOff)
        XCTAssertEqual(appState.bluetoothAvailability, .poweredOff)
        XCTAssertFalse(appState.blePoweredOn)
        XCTAssertEqual(appState.bleStatusText, "Bluetooth is off")
        XCTAssertTrue(appState.bluetoothAvailability.showsPersistentWarning)
        XCTAssertEqual(
            appState.bluetoothAvailability.warningMessage,
            "Bluetooth is off. Turn it on to find friends and send nearby messages."
        )

        appState.refreshBluetoothState(overrideState: .unauthorized)
        XCTAssertEqual(appState.bluetoothAvailability, .permissionDenied)
        XCTAssertFalse(appState.blePoweredOn)
        XCTAssertEqual(appState.bleStatusText, "Allow Bluetooth in Settings")
        XCTAssertTrue(appState.bluetoothAvailability.showsPersistentWarning)

        appState.refreshBluetoothState(overrideState: .poweredOn)
        XCTAssertEqual(appState.bluetoothAvailability, .available)
        XCTAssertTrue(appState.blePoweredOn)
        XCTAssertEqual(appState.bleStatusText, "Bluetooth on")
        XCTAssertFalse(appState.bluetoothAvailability.showsPersistentWarning)
    }
}
