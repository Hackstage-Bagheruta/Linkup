import AVFoundation
import CoreLocation
import Foundation
import UIKit

// P1 permission onboarding (task 11a6cd45, audit be1b09e0 §3 matrix / §5 acceptance criteria).
//
// One normalized vocabulary for all four OS permissions, so a single card, one set of copy strings
// (`PermissionCopy`) and one Settings route describe Bluetooth, Camera, Location and Notifications the same
// way on both platforms. Everything here is pure: no manager is created, no prompt is requested, no UI is
// built — `PermissionSettingsLink` only *builds* the URL the caller opens.

/// The four OS permissions LinkUp can ask for. Order = the order the audit's matrix uses.
enum PermissionKind: String, CaseIterable, Sendable {
    case bluetooth
    case camera
    case location
    case notifications
}

/// Normalized answer of the OS for one permission.
///
/// `notDetermined` — never asked (the only state in which iOS can still show the system prompt).
/// `granted`       — the feature works.
/// `denied`        — the user said no (iOS: only Settings can undo it).
/// `restricted`    — Screen Time / MDM / missing hardware: the user cannot change it, so never promise Settings.
enum PermissionOutcome: Equatable, Sendable {
    case notDetermined
    case granted
    case denied
    case restricted

    /// CoreBluetooth result, as `AppState` already normalizes it for the radar banner.
    static func from(bluetooth availability: BluetoothAvailability) -> PermissionOutcome {
        switch availability {
        case .available:
            return .granted
        case .permissionDenied:
            return .denied
        case .unsupported:
            return .restricted
        case .poweredOff, .starting:
            // The radio switch is not a permission answer; the OS prompt may still be pending.
            return .notDetermined
        }
    }

    /// `CLLocationManager.authorizationStatus` (used by the offline map's own controller).
    static func from(location status: CLAuthorizationStatus) -> PermissionOutcome {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorizedWhenInUse, .authorizedAlways:
            return .granted
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .restricted
        }
    }

    /// `AVCaptureDevice.authorizationStatus(for: .video)` (QR scanner).
    static func from(camera status: AVAuthorizationStatus) -> PermissionOutcome {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorized:
            return .granted
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .restricted
        }
    }

    /// `UNUserNotificationCenter` status, as announcements already read it.
    static func from(notifications status: AnnouncementNotificationAuthStatus) -> PermissionOutcome {
        switch status {
        case .authorized:
            return .granted
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        }
    }
}

/// What a screen should render for one permission.
enum PermissionUIState: Equatable, Sendable {
    /// Explain, then let the user trigger the system prompt (`Enable Bluetooth` / `Show my location`).
    case ask
    /// Nothing to do: the feature is on.
    case active
    /// Denied: explanation + "Open Settings" (the only way back on iOS).
    case needsSettings
    /// Restricted (Screen Time / MDM / hardware): explanation only, never a Settings promise.
    case blocked
}

enum PermissionGuidance {
    static func uiState(for outcome: PermissionOutcome) -> PermissionUIState {
        switch outcome {
        case .notDetermined: return .ask
        case .granted: return .active
        case .denied: return .needsSettings
        case .restricted: return .blocked
        }
    }

    /// True only when sending the user to Settings can actually change the answer.
    static func canOpenSettings(for outcome: PermissionOutcome) -> Bool {
        uiState(for: outcome) == .needsSettings
    }

    /// True when the caller should show the pre-prompt and trigger the OS dialog itself.
    static func needsSystemPrompt(for outcome: PermissionOutcome) -> Bool {
        uiState(for: outcome) == .ask
    }
}

/// Limited Read-Only Mode: what still works after "Not now" on the Bluetooth step, or after a denial.
/// Pure so the radar, conversations and map can agree without asking CoreBluetooth anything.
struct LimitedModeCapabilities: Equatable, Sendable {
    /// Discovery of friends nearby (BLE scan/advertise). Needs the transport.
    let canFindFriends: Bool
    /// Sending/relaying messages over BLE.
    let canSendMessages: Bool
    /// Receiving official announcements live over BLE (cached ones stay readable either way).
    let canReceiveLiveAlerts: Bool
    /// Cached stages, saved conversations, the offline map, this phone's own QR.
    let canReadCachedContent: Bool
    /// Showing ("My QR") so a friend can pair with this phone.
    let canShowOwnQR: Bool
}

enum LimitedMode {
    static func capabilities(isLimited: Bool) -> LimitedModeCapabilities {
        LimitedModeCapabilities(
            canFindFriends: !isLimited,
            canSendMessages: !isLimited,
            canReceiveLiveAlerts: !isLimited,
            canReadCachedContent: true,
            canShowOwnQR: true
        )
    }
}

/// First-run Bluetooth step state, including the upgrade path for installs that already had BLE running.
enum BluetoothOnboardingDefaults {
    /// - Parameters:
    ///   - usernameChosen: LOW-8 step 1 already finished (persisted).
    ///   - storedAnswered: persisted answer of the Bluetooth step, `nil` on a fresh install.
    ///   - storedEnabled: persisted "the user turned Bluetooth on for LinkUp", `nil` on a fresh install.
    /// - Returns: whether the step must still be shown and whether the transport may start.
    ///
    /// An install that already ran BLE (username chosen before this build, no stored answer) keeps working:
    /// the step is considered answered and enabled, so an upgrade never silently drops to Limited Mode.
    static func initialState(usernameChosen: Bool, storedAnswered: Bool?, storedEnabled: Bool?)
        -> (answered: Bool, enabled: Bool) {
        if let storedAnswered {
            // This build already answered the step: honour the stored answer, never re-ask.
            return (storedAnswered, storedEnabled ?? storedAnswered)
        }
        // Fresh install: the step is still pending.
        if !usernameChosen { return (false, false) }
        // Upgrade from a build without the step: the user already ran BLE, keep it running.
        return (true, storedEnabled ?? true)
    }
}

/// The exact URL string for each permission's Settings screen. Building it is pure; opening it is the caller's.
enum PermissionSettingsLink {
    /// iOS 16 deployment target: `openNotificationSettingsURLString` (15.4+) exists, no availability guard needed.
    static func urlString(for kind: PermissionKind) -> String {
        switch kind {
        case .notifications:
            return UIApplication.openNotificationSettingsURLString
        case .bluetooth, .camera, .location:
            return UIApplication.openSettingsURLString
        }
    }
}
