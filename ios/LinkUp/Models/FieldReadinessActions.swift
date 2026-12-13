import AVFoundation
import CoreLocation
import CoreMotion
import Foundation
import UIKit

// FIELD-AUDIT (feat/field-permission-audit) — the "do it now" half of an action.
//
// The pure model only says WHICH action a state offers (`FieldReadinessAction`). This file is the only place that
// turns an action into an OS call, so the model stays testable on Linux and there is exactly one implementation of
// "ask" and one of "open Settings" per capability. Nothing here caches or infers a result: every requester reports
// back through `onDone`, and the caller re-observes (`FieldReadinessMonitor.refresh()`), which is what makes a
// grant appear immediately instead of on the next launch.

/// Triggers the system prompt for a capability that is still `notDetermined`.
///
/// The prompts are asked from objects that are deliberately RETAINED here and never have delegates of their own:
/// the app's real managers (CoreBluetooth in `LinkUpBLEManager`, CoreLocation in `AppState`) already hold the live
/// session, and a second delegate would only race them. The authorization answer is global to the app, so the
/// granting prompt is enough — the actual data then flows through the existing managers.
@MainActor
enum FieldPermissionPrimer {
    /// Kept alive for the lifetime of the app: a prompt whose owner deallocates mid-dialog has nowhere to land.
    private static var locationManager: CLLocationManager?
    private static var pedometers: [CMPedometer] = []

    /// Location when-in-use. Called only for `.notDetermined`; a denied grant is a Settings action, never a prompt.
    static func requestLocation() {
        if locationManager == nil { locationManager = CLLocationManager() }
        locationManager?.requestWhenInUseAuthorization()
    }

    /// Motion & Fitness. iOS shows the Motion & Fitness prompt the first time an app queries the pedometer or the
    /// activity manager — there is no `requestAuthorization` for it. A one-minute query is the smallest query that
    /// carries the prompt, and its completion is the first moment the answer can be re-read.
    static func requestMotion(_ completion: @escaping () -> Void) {
        let pedometer = CMPedometer()
        pedometers.append(pedometer)
        let to = Date()
        pedometer.queryPedometerData(from: to.addingTimeInterval(-60), to: to) { _, _ in
            Task { @MainActor in
                pedometers.removeAll { $0 === pedometer }
                completion()
            }
        }
    }

    /// Camera (QR scanning). Async by API; forwarded to the main actor once the user has answered.
    static func requestCamera(_ completion: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { _ in
            Task { @MainActor in completion() }
        }
    }
}

extension AppState {
    /// Performs the model's `ask` action for one capability, then hands control back so the caller can re-observe.
    ///
    /// Bluetooth and notifications reuse the paths the app already has (they own the managers), so there is no
    /// second permission surface for them.
    func fieldReadinessAsk(_ capability: FieldCapability, onDone: @escaping () -> Void) {
        switch capability {
        case .bluetooth:
            enableBluetoothFromLimitedMode()
            onDone()
        case .notifications:
            requestAnnouncementNotificationPermissionIfNeeded()
            onDone()
        case .location:
            FieldPermissionPrimer.requestLocation()
            onDone()
        case .camera:
            FieldPermissionPrimer.requestCamera { onDone() }
        case .motionFitness:
            FieldPermissionPrimer.requestMotion { onDone() }
        }
    }
}
