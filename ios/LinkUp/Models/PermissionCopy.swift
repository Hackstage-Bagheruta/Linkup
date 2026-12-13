import Foundation

// P1 permission onboarding (task 11a6cd45, audit be1b09e0 §3 matrix). EVERY user-facing permission string
// lives here and only here, so the Android port can mirror the wording word for word. The rationale lines for
// Bluetooth / Camera / Location / Notifications are the audit's own pre-prompt copy, unchanged.
//
// Rules this copy follows (audit §5):
//  · non-coercive: every step and every denied state has a way out ("Not now", the fallback action, or dismiss);
//  · names the benefit, not the API ("find friends, chat, receive alerts");
//  · never promises Settings can fix a restriction (Screen Time / MDM);
//  · never claims LinkUp can switch iOS Bluetooth on by itself.

enum PermissionCopy {
    // MARK: - Step 2: the one Bluetooth explainer

    static let bluetoothStepTitle = "Find friends without a signal"
    static let bluetoothStepBody = "LinkUp connects directly to nearby phones over Bluetooth so you can find friends, chat, and receive official alerts with no cell signal or Wi-Fi."
    static let bluetoothStepPrimary = "Enable Bluetooth"
    static let bluetoothStepSecondary = "Not now"
    static let bluetoothStepFootnote = "Only Bluetooth is asked now. Camera, location and notifications are asked later, only when you use those features."

    // MARK: - Limited Read-Only Mode (after "Not now", or after a denial)

    static let limitedModeBadge = "Limited mode"
    static let limitedModeTitle = "Bluetooth is off for LinkUp"
    static let limitedModeBody = "Alerts, the offline map, your saved chats and your QR still work. Finding friends, messaging and live alerts come back when you enable Bluetooth."
    static let limitedModeEnable = "Enable Bluetooth"
    /// Same words as `BluetoothAvailability.settingsActionTitle`, so the app has one label for the route.
    static let openSettings = "Open Settings"

    // MARK: - Per-permission rationale (pre-prompt), denial and restriction copy

    /// One permission's two lines of copy.
    struct Hint: Equatable, Sendable {
        let title: String
        let body: String
    }

    static func rationale(for kind: PermissionKind) -> Hint {
        switch kind {
        case .bluetooth:
            return Hint(title: "Bluetooth is how LinkUp works offline",
                        body: bluetoothStepBody)
        case .camera:
            return Hint(title: "Scan a friend's code",
                        body: "LinkUp uses the camera only to scan a friend's LinkUp code or an organizer key offline. Nothing is recorded or uploaded.")
        case .location:
            return Hint(title: "Show my location",
                        body: "Use on-device GPS (works in Airplane Mode) to show your own dot on the offline festival map. Your location is never shared.")
        case .notifications:
            return Hint(title: "Festival alerts and messages",
                        body: "Get notified offline when organizers send an official festival alert or when a friend's message arrives.")
        }
    }

    /// Denied: the user can still fix this in Settings.
    static func deniedHint(for kind: PermissionKind) -> Hint {
        switch kind {
        case .bluetooth:
            return Hint(title: "Bluetooth permission is off",
                        body: "Allow Bluetooth for LinkUp in iOS Settings to find friends and send nearby messages.")
        case .camera:
            return Hint(title: "Camera access is off",
                        body: "Allow Camera for LinkUp in iOS Settings to scan codes, or paste an invite link instead.")
        case .location:
            return Hint(title: "Location is off for LinkUp",
                        body: "Allow Location for LinkUp in iOS Settings to see your own dot on the offline map. The map keeps working without it.")
        case .notifications:
            return Hint(title: "Alerts are off in iOS Settings",
                        body: "Turn on notifications for LinkUp to get festival alerts and message banners. Announcements and unread badges keep working without them.")
        }
    }

    /// Restricted (Screen Time / MDM / no hardware): explaining is all we may do.
    static func restrictedHint(for kind: PermissionKind) -> Hint {
        let feature: String
        switch kind {
        case .bluetooth: feature = "Bluetooth"
        case .camera: feature = "Camera"
        case .location: feature = "Location"
        case .notifications: feature = "Notifications"
        }
        return Hint(title: "\(feature) is blocked on this phone",
                    body: "A device restriction (Screen Time, a school or work profile, or missing hardware) blocks \(feature.lowercased()) for LinkUp. Nothing in the app can change this; the rest of the app keeps working.")
    }

    /// Ask state: the action label that triggers the system prompt, per feature.
    static func askActionTitle(for kind: PermissionKind) -> String {
        switch kind {
        case .bluetooth: return bluetoothStepPrimary
        case .camera: return "Allow camera"
        case .location: return "Show my location"
        case .notifications: return "Turn on alerts"
        }
    }

    /// The fallback that makes a denial harmless (audit §3 rows: camera, location, notifications).
    static func fallbackHint(for kind: PermissionKind) -> String? {
        switch kind {
        case .camera: return "You can still pair: paste an invite link, or show your QR for a friend to scan."
        case .location: return "The offline map, stages and crowd levels work without your dot."
        case .notifications: return "Alerts and messages still arrive in the app, with unread badges."
        case .bluetooth: return limitedModeBody
        }
    }

    // MARK: - Radar / map entry points after Limited Mode

    /// Radar banner action label: never started → "Enable Bluetooth"; denied → "Open Settings"; a device
    /// restriction has no button at all, because neither Settings nor the app can lift it.
    static func bluetoothBannerAction(for outcome: PermissionOutcome) -> String? {
        switch outcome {
        case .notDetermined: return limitedModeEnable
        case .denied: return openSettings
        case .granted, .restricted: return nil
        }
    }
}
