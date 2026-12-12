import CoreBluetooth
import Foundation

/// Normalized CoreBluetooth availability state for UI warnings and foreground rechecks.
///
/// Models permission denial (`.permissionDenied`) separately from the radio being switched off
/// (`.poweredOff`), and avoids showing a false "Bluetooth is off" warning while CoreBluetooth is
/// initializing (`.starting`) or unsupported on the device (`.unsupported`).
public enum BluetoothAvailability: Equatable, Sendable {
    case available
    case poweredOff
    case permissionDenied
    case unsupported
    case starting

    public init(cbState: CBManagerState) {
        switch cbState {
        case .poweredOn:
            self = .available
        case .poweredOff:
            self = .poweredOff
        case .unauthorized:
            self = .permissionDenied
        case .unsupported:
            self = .unsupported
        case .unknown, .resetting:
            self = .starting
        @unknown default:
            self = .starting
        }
    }

    public var isAvailable: Bool {
        self == .available
    }

    /// True only when the user can resolve the issue in Settings (Bluetooth off or permission denied).
    public var showsPersistentWarning: Bool {
        switch self {
        case .poweredOff, .permissionDenied:
            return true
        case .available, .unsupported, .starting:
            return false
        }
    }

    public var warningMessage: String? {
        switch self {
        case .poweredOff:
            return "Bluetooth is off. Turn it on to find friends and send nearby messages."
        case .permissionDenied:
            return "Bluetooth permission is off. Allow Bluetooth in Settings to find friends and send nearby messages."
        case .unsupported:
            return "Bluetooth is unavailable on this phone."
        case .available, .starting:
            return nil
        }
    }

    public var showsSettingsAction: Bool {
        switch self {
        case .poweredOff, .permissionDenied:
            return true
        case .available, .unsupported, .starting:
            return false
        }
    }

    /// Never implies LinkUp can toggle iOS Bluetooth directly.
    public var settingsActionTitle: String {
        "Open Settings"
    }

    public var iconSystemName: String {
        switch self {
        case .poweredOff:
            return "antenna.radiowaves.left.and.right.slash"
        case .permissionDenied:
            return "hand.raised.slash.fill"
        case .unsupported:
            return "exclamationmark.triangle.fill"
        case .available, .starting:
            return "antenna.radiowaves.left.and.right"
        }
    }

    public var accessibilityLabel: String {
        if let warningMessage {
            return warningMessage
        }
        switch self {
        case .available:
            return "Bluetooth is on."
        case .starting:
            return "Bluetooth starting."
        case .poweredOff, .permissionDenied, .unsupported:
            return ""
        }
    }
}

/// Pure, testable coordinator for Bluetooth warning banner state across radio updates and
/// foreground returns. Never presents blocking dialogs.
public struct BluetoothWarningCoordinator: Equatable, Sendable {
    public private(set) var availability: BluetoothAvailability
    /// Invariant: LinkUp never shows repeat blocking dialogs/alerts for Bluetooth state.
    public private(set) var didShowBlockingDialog: Bool = false
    public private(set) var recheckCount: Int = 0

    public init(availability: BluetoothAvailability = .starting) {
        self.availability = availability
    }

    public mutating func update(cbState: CBManagerState) {
        availability = BluetoothAvailability(cbState: cbState)
    }

    public mutating func handleForegroundReturn(currentState: CBManagerState) {
        recheckCount += 1
        availability = BluetoothAvailability(cbState: currentState)
    }

    public var shouldShowBanner: Bool {
        availability.showsPersistentWarning
    }

    public var bannerMessage: String? {
        availability.warningMessage
    }
}
