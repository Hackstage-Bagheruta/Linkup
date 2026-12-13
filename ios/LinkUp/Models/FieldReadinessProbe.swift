import AVFoundation
import Combine
import CoreLocation
import CoreMotion
import Foundation
import UIKit

// FIELD-AUDIT (feat/field-permission-audit) — the device half.
//
// This is the ONLY file in the feature that imports an SDK, and it does one thing: turn the OS's answers into the
// pure `FieldReadinessObservation` the model consumes. Every decision — what counts as a problem, what the banner
// says, which action a state offers — lives in `FieldReadiness.swift`, which compiles on Linux. That split is why
// the "Motion & Fitness was never granted" matrix is covered by a real test instead of by a device build.
//
// Two answers are deliberately NOT read here:
//   · Bluetooth, because CoreBluetooth's state arrives asynchronously through `LinkUpBLEManager` and `AppState`
//     already normalises it (`BluetoothAvailability`). Re-creating a CBCentralManager here would show a second
//     permission surface and could race the real one.
//   · Notifications, because `UNUserNotificationCenter.current().getNotificationSettings` is async and `AppState`
//     already tracks the answer for the announcements feature.
// Both are injected, so the probe is a plain struct with no manager of its own for them.

/// Maps `BluetoothAvailability` onto the field model's (permission, radio) pair.
///
/// `poweredOff` maps to **granted + off** on purpose: iOS reports `.unauthorized` when LinkUp is not allowed to
/// use the radio, so a `.poweredOff` central has already been allowed — the only thing wrong is the radio switch.
/// Reading it the other way round would show "Bluetooth has not been asked" for a phone whose Bluetooth is simply
/// off, and send the user to the wrong action.
public enum FieldBluetoothMapping {
    public static func permission(from availability: BluetoothAvailability) -> FieldPermissionStatus {
        switch availability {
        case .available, .poweredOff: return .granted
        case .permissionDenied: return .denied
        case .unsupported: return .restricted
        case .starting: return .notDetermined
        }
    }

    public static func radio(from availability: BluetoothAvailability) -> FieldBluetoothRadio {
        switch availability {
        case .available: return .on
        case .poweredOff: return .off
        case .permissionDenied, .unsupported, .starting: return .notReporting
        }
    }
}

/// Motion & Fitness, as CoreMotion reports it.
///
/// `CMPedometer` is the one that produces the step cadence own-velocity needs, and `CMMotionManager`'s device
/// motion needs the same grant, so the two are combined: one denied and the feature is dead, one restricted and
/// only a device restriction can explain it. Both statics are free — they never prompt.
public enum FieldMotionMapping {
    public static func status(
        pedometer: CMAuthorizationStatus,
        deviceMotion: CMAuthorizationStatus
    ) -> FieldPermissionStatus {
        let statuses = [pedometer, deviceMotion]
        if statuses.contains(.denied) { return .denied }
        if statuses.contains(.restricted) { return .restricted }
        if statuses.allSatisfy({ $0 == .authorized }) { return .granted }
        // Anything still unasked: the prompt is available, which is a different action from Settings.
        return .notDetermined
    }
}

/// The live probe. Cheap, synchronous and side-effect free: reading an authorization status never prompts, and no
/// delegate is installed, so constructing this from a view cannot produce a dialog.
public final class SystemFieldReadinessProbe: FieldReadinessProbing {
    /// Supplied by `AppState` (`@Published bluetoothAvailability`).
    private let bluetoothProvider: () -> BluetoothAvailability
    /// Supplied by `AppState` (`announcementNotificationStatus` + `notificationStatusKnown`).
    private let notificationsProvider: () -> (known: Bool, status: AnnouncementNotificationAuthStatus)
    /// Held so `authorizationStatus` / `accuracyAuthorization` describe the same manager every refresh. Created
    /// once, on the main actor; it requests nothing and has no delegate.
    private let locationManager: CLLocationManager

    public init(
        bluetooth: @escaping () -> BluetoothAvailability,
        notifications: @escaping () -> (known: Bool, status: AnnouncementNotificationAuthStatus)
    ) {
        self.bluetoothProvider = bluetooth
        self.notificationsProvider = notifications
        self.locationManager = CLLocationManager()
    }

    public func observe() -> FieldReadinessObservation {
        let bluetooth = bluetoothProvider()
        let notifications = notificationsProvider()
        return FieldReadinessObservation(
            motion: FieldMotionMapping.status(
                pedometer: CMPedometer.authorizationStatus(),
                deviceMotion: CMMotionActivityManager.authorizationStatus()
            ),
            bluetoothPermission: FieldBluetoothMapping.permission(from: bluetooth),
            bluetoothRadio: FieldBluetoothMapping.radio(from: bluetooth),
            location: Self.locationStatus(locationManager.authorizationStatus),
            locationAccuracy: locationManager.accuracyAuthorization == .reducedAccuracy ? .reduced : .full,
            camera: Self.cameraStatus(AVCaptureDevice.authorizationStatus(for: .video)),
            // Until the answer is known the honest state is "not asked": iOS will still show the prompt.
            notifications: notifications.known ? Self.notificationsStatus(notifications.status) : .notDetermined
        )
    }

    static func locationStatus(_ status: CLAuthorizationStatus) -> FieldPermissionStatus {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorizedWhenInUse, .authorizedAlways: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .restricted
        }
    }

    static func cameraStatus(_ status: AVAuthorizationStatus) -> FieldPermissionStatus {
        switch status {
        case .notDetermined: return .notDetermined
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .restricted
        }
    }

    static func notificationsStatus(_ status: AnnouncementNotificationAuthStatus) -> FieldPermissionStatus {
        switch status {
        case .authorized: return .granted
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        }
    }
}

/// Observable wrapper the SwiftUI views use: holds a `FieldReadinessSession`, so a refresh re-reads the probe and
/// never replays a cached answer.
@MainActor
public final class FieldReadinessMonitor: ObservableObject {
    @Published public private(set) var report: FieldReadinessReport
    private var session: FieldReadinessSession

    public init(probe: FieldReadinessProbing) {
        self.session = FieldReadinessSession(probe: probe)
        self.report = session.report
    }

    /// Convenience for the views: the system probe over `AppState`'s two asynchronous answers.
    public convenience init(bluetooth: @escaping () -> BluetoothAvailability,
                            notifications: @escaping () -> (known: Bool, status: AnnouncementNotificationAuthStatus)) {
        self.init(probe: SystemFieldReadinessProbe(bluetooth: bluetooth, notifications: notifications))
    }

    public func refresh() {
        report = session.refresh()
    }

    public var observationCount: Int { session.observationCount }
}

/// The two UWB field-test flags, read the way the code reads them, with their provenance.
///
/// `stored` uses `object(forKey:)` rather than `bool(forKey:)` on purpose: `bool(forKey:)` returns `false` for an
/// absent key, which cannot be told apart from an explicit NO — and "is this ON because someone set it, or because
/// a DEBUG default did?" is exactly the question the panel has to answer.
public enum UWBFieldFlags {
    public static func audits(
        defaults: UserDefaults = .standard,
        isDebugBuild: Bool
    ) -> [FieldFlagAudit] {
        [
            FieldFlagAudit.evaluate(
                key: RadarUWBPolicy.enabledDefaultsKey,
                title: "UWB on the radar",
                stored: defaults.object(forKey: RadarUWBPolicy.enabledDefaultsKey) as? Bool,
                unsetDefault: false,
                unsetDefaultIsDebugOnly: false,
                isDebugBuild: isDebugBuild
            ),
            rangeRateAudit(defaults: defaults, isDebugBuild: isDebugBuild),
        ]
    }

    private static func rangeRateAudit(defaults: UserDefaults, isDebugBuild: Bool) -> FieldFlagAudit {
        #if DEBUG
        let unsetDefault = RangeRateBearingPolicy.unsetDefault
        return FieldFlagAudit.evaluate(
            key: RangeRateBearingPolicy.enabledDefaultsKey,
            title: "Range-rate bearing",
            stored: defaults.object(forKey: RangeRateBearingPolicy.enabledDefaultsKey) as? Bool,
            unsetDefault: unsetDefault,
            // `RangeRateBearingPolicy` documents its DEBUG value as a field-test default, not a product decision.
            unsetDefaultIsDebugOnly: unsetDefault != RangeRateBearingPolicy.releaseUnsetDefault,
            isDebugBuild: isDebugBuild
        )
        #else
        return FieldFlagAudit(
            key: RangeRateBearingPolicy.enabledDefaultsKey,
            title: "Range-rate bearing",
            isEnabled: RangeRateBearingPolicy.isEnabled(in: defaults),
            source: defaults.object(forKey: RangeRateBearingPolicy.enabledDefaultsKey) == nil
                ? .releaseDefault
                : .setExplicitly
        )
        #endif
    }

    /// True in DEBUG builds. Used for the panel's footnote only.
    public static var isDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}

/// The Settings route for a capability. Built here so the model stays pure, and shared with the P1 permission
/// module (`PermissionSettingsLink`) where one already exists — the app must have ONE route per permission.
public enum FieldSettingsRoute {
    /// `nil` never happens: every capability has a page, which is why the banner always has an action for `denied`.
    ///
    /// Motion & Fitness is the exception to the per-permission pane rule: iOS has no documented URL for
    /// Privacy & Security → Motion & Fitness, so the honest target is the app's own Settings page (where the
    /// user can still reach the app's other grants) and the copy carries the exact path.
    public static func urlString(for capability: FieldCapability) -> String {
        switch capability {
        case .notifications:
            return PermissionSettingsLink.urlString(for: .notifications)
        case .bluetooth:
            return PermissionSettingsLink.urlString(for: .bluetooth)
        case .camera:
            return PermissionSettingsLink.urlString(for: .camera)
        case .location:
            return PermissionSettingsLink.urlString(for: .location)
        case .motionFitness:
            // Not routed through another capability's route on purpose: if LinkUp's Bluetooth route ever changes,
            // the Motion & Fitness link must not silently follow it.
            return UIApplication.openSettingsURLString
        }
    }

    /// The path to read out when the deep link cannot land on the toggle itself.
    public static func manualPath(for capability: FieldCapability) -> String? {
        guard capability == .motionFitness else { return nil }
        return "Settings › Privacy & Security › Motion & Fitness"
    }
}
