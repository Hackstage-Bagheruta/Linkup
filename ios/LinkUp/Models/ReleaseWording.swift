import Foundation

/// Attendee-facing wording shared by the app and the widget (task 30f6662a, docs/design/terminology.md).
/// Release screens never show protocol names, key types, hex ids, radio units or algorithm names;
/// every distance is an estimate and always starts with "About".
enum ReleaseWording {
    // MARK: Distance

    /// "About 3 m" — rounded to whole metres, never below 1 m (the estimate is not that precise).
    static func aboutDistance(meters: Double) -> String {
        guard meters.isFinite else { return "Distance unknown" }
        let rounded = max(1, Int(meters.rounded()))
        return "About \(rounded) m"
    }

    /// Proximity bucket word from the smoothed distance estimate.
    static func proximity(meters: Double) -> String {
        guard meters.isFinite else { return "Nearby" }
        switch meters {
        case ..<1.5: return "Very close"
        case ..<5: return "Close"
        case ..<12: return "Nearby"
        default: return "Far"
        }
    }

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

    /// "About 12 people around"; clear states when there is no data or Bluetooth is unavailable.
    static func peopleAround(_ count: Int?, bluetoothOn: Bool = true) -> String {
        guard bluetoothOn else { return "Crowd estimate unavailable" }
        guard let count, count > 0 else { return "No one detected yet" }
        return "About \(count) people around"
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

    // MARK: Status

    static let worksOffline = "Works offline · Bluetooth on"
    static let officialBadge = "Official"
    static let fromOrganizers = "From the organizers"
}
