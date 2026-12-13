import Foundation

/// Attendee-facing wording shared by the app and the widget (task 30f6662a, docs/design/terminology.md).
/// Release screens never show protocol names, key types, hex ids, radio units or algorithm names;
/// every distance is an estimate and always starts with "About".
enum ReleaseWording {
    // MARK: Distance

    // Proximity words come from the CAL-2 RSSI bands: see `ReleaseWording.proximity(band:)` and
    // `proximityText(band:distanceM:)` in Signal/Cal2Rssi.swift (app target only; this file is also
    // compiled into the widget, which has no radar). The earlier meter-based 4-word mapping with
    // "Close" is gone: meters are off by ×2 or more beyond Very close.

    // MARK: Relay path

    /// "Connected directly" / "Via 1 phone" / "Via 2 phones" — hop ids stay in the Developer area.
    static func relayPath(relays: Int) -> String {
        switch relays {
        case ...0: return "Connected directly"
        case 1: return "Via 1 phone"
        default: return "Via \(relays) phones"
        }
    }

    // MARK: Crowd estimate (local Bluetooth estimate, never an exact head count)

    static let crowdEstimateTitle = "Estimated nearby crowd"
    static let crowdEstimateDisclaimer =
        "An approximate estimate based on phones detected nearby, not a count of people."

    /// CAL-1 people range: "About 800–2,000 people around" from the precomputed range "800–2,000".
    /// nil range → "—" (not enough data yet); Bluetooth off → "Crowd estimate unavailable".
    /// Release screens never show a single people number.
    static func peopleRange(_ range: String?, bluetoothOn: Bool = true) -> String {
        guard bluetoothOn else { return "Crowd estimate unavailable" }
        guard let range, !range.isEmpty else { return "—" }
        return "About \(range) people around"
    }

    // MARK: Stages

    /// "~12 min wait".
    static func queueWait(minutes: Int) -> String {
        "~\(max(0, minutes)) min wait"
    }

    /// "Crowd: Busy" (organizer crowd level word, from CROWD-COLORS).
    static func crowdLevel(_ level: Int) -> String {
        "Crowd: \(CrowdScale.label(forLevel: level))"
    }

    static let stagesFooter = "Crowd level from the organizers and nearby phones."

    // MARK: Radar

    static let directionUnknownHint = "Direction unknown — move apart or go outdoors"

    /// RADAR-CAPABILITY-GATE (`7043b388`): the Settings row under "Radar & Find". Parity with Android
    /// `ReleaseWording.kt` (`RADAR_RANGING_*`), pinned by `RadarRangingCopyParityTest`. Plain language
    /// only: no model names, ids, or device-identifying text.
    enum RadarRangingCopy {
        static let section = "Radar & Find"
        static let row = "Friend direction"
        static let none =
            "This phone has no UWB or Wi-Fi ranging: friend direction is unavailable. Distances are estimates."
        static let distanceOnly =
            "This phone can measure distance to a friend over Wi-Fi, but not direction: the radar shows who is nearby and never draws an arrow. Distances are estimates."
        static let direction =
            "This phone supports UWB ranging: the radar can show distance and direction for a friend whose phone supports it too. Distances are estimates."
        static let noneHint = "The list below still shows which friends are nearby."
    }

    // MARK: Status

    static let worksOffline = "Works offline · Bluetooth on"
    static let officialBadge = "Official"
    static let fromOrganizers = "From the organizers"

    // MARK: Force-quit (NOTIF-2)

    static let forceQuitNotificationTitle = "LinkUp"
    static let forceQuitNotificationBody =
        "LinkUp is closed — you won't get messages from friends nearby. Tap to reopen."
    /// Shown in the notifications onboarding step and in Settings.
    static let keepInBackgroundTip =
        "Keep LinkUp in the background — don't swipe it away from the app switcher. If you do, messages wait until you open it again."
}
