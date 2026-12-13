import Foundation

/// RADAR-INDOOR-1 (5f65ead9, research F6): "positioning is approximate here" — a port of core/radar/indoor_fix.mjs
/// that must reproduce core/radar/traces/indoor_fix_vectors.json. Inputs are accuracy / provider / motion fields
/// and timestamps only: never coordinates.
///
/// Poor fix: iOS `horizontalAccuracy >= 27 m` with negative `speedAccuracy` AND `courseAccuracy` (Wi-Fi grade), or
/// (Android shape, kept for the vectors) provider `network`/`fused` without GNSS. Approximate once poor fixes are
/// sustained for >= 20 s; a good fix or a gap > 5 s between own fixes restarts the run.
public enum IndoorFix {
    public static let minAccuracyM: Double = 27
    public static let sustainedSec: Double = 20
    public static let maxGapSec: Double = 5

    public enum Reason: String, Equatable, Sendable {
        case invalidFix = "invalid_fix"
        case outOfOrder = "out_of_order"
        case goodFix = "good_fix"
        case poorPending = "poor_pending"
        case poorSustained = "poor_sustained"
        case gapResetGoodFix = "gap_reset_good_fix"
        case gapResetPoorFix = "gap_reset_poor_fix"
    }

    /// One own fix in the normalized shape. `provider`/`hasGnss` non-nil = Android shape.
    public struct Sample: Equatable, Sendable {
        public var at: Double
        public var accuracyM: Double
        public var speedAccuracy: Double?
        public var courseAccuracy: Double?
        public var provider: String?
        public var hasGnss: Bool?

        public init(at: Double, accuracyM: Double, speedAccuracy: Double? = nil, courseAccuracy: Double? = nil,
                    provider: String? = nil, hasGnss: Bool? = nil) {
            self.at = at
            self.accuracyM = accuracyM
            self.speedAccuracy = speedAccuracy
            self.courseAccuracy = courseAccuracy
            self.provider = provider?.lowercased()
            self.hasGnss = hasGnss
        }

        var isAndroidShape: Bool { provider != nil || hasGnss != nil }
        /// Core `normalizeFix` returns null for a non-finite time / accuracy or a negative accuracy (invalid fix).
        var isValid: Bool { at.isFinite && accuracyM.isFinite && accuracyM >= 0 }
    }

    public struct State: Equatable, Sendable {
        public var approximate = false
        public var poorSinceSec: Double?
        public var lastAtSec: Double?
        public var reason: Reason?
        public init() {}
    }

    public static func isPoor(_ s: Sample) -> Bool {
        guard s.isValid else { return false }
        if s.isAndroidShape {
            guard s.hasGnss == false else { return false }
            return s.provider == "network" || s.provider == "fused"
        }
        guard let speed = s.speedAccuracy, let course = s.courseAccuracy else { return false }
        return s.accuracyM >= minAccuracyM && speed < 0 && course < 0
    }

    /// Core `indoorFixStep`. Pure: returns the next state.
    public static func step(_ prev: State, _ s: Sample) -> State {
        var next = prev
        guard s.isValid else {
            next.reason = .invalidFix
            return next
        }
        if let last = prev.lastAtSec, s.at < last {
            next.reason = .outOfOrder
            return next
        }
        let gapTooLong = prev.lastAtSec.map { s.at - $0 > maxGapSec } ?? false
        guard isPoor(s) else {
            return State(approximate: false, poorSinceSec: nil, lastAtSec: s.at,
                         reason: gapTooLong ? .gapResetGoodFix : .goodFix)
        }
        let since = (gapTooLong || prev.poorSinceSec == nil) ? s.at : prev.poorSinceSec!
        let approximate = s.at - since >= sustainedSec
        return State(approximate: approximate, poorSinceSec: since, lastAtSec: s.at,
                     reason: approximate ? .poorSustained : (gapTooLong ? .gapResetPoorFix : .poorPending))
    }

    /// Core `indoorFixEffects`: approximate → no bearing (F2) and distances from the RSSI bands; otherwise nil/nil
    /// (the caller decides).
    public static func effects(approximate: Bool) -> (bearingKnown: Bool?, distanceSource: String?) {
        approximate ? (false, "rssi") : (nil, nil)
    }
}

extension IndoorFix.State {
    init(approximate: Bool, poorSinceSec: Double?, lastAtSec: Double?, reason: IndoorFix.Reason?) {
        self.approximate = approximate
        self.poorSinceSec = poorSinceSec
        self.lastAtSec = lastAtSec
        self.reason = reason
    }
}
