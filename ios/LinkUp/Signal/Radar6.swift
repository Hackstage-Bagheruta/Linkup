import Foundation

/// RADAR r6 (SPEC_CHANGE #6814, core task 2c543821, iOS task 9ba33e47): a friend with a GPS fix is ALWAYS a
/// point on the radar, with an uncertainty halo around the point. No ring around me.
/// Pure port of `core/radar/radar.mjs` r6 (`smoothFixes`, `plotR6`, `pickRangeM`); replays
/// `core/radar/traces/radar6_vectors.json` in `Radar6VectorTests`.
public enum Radar6 {
    /// Fixes more than this from `now` (either side) are ignored by the smoother.
    public static let smoothWindowSec: Double = 10
    /// BLE LOC peer fix TTL; NET callers pass 60.
    public static let peerFixTtlSec: Double = 45
    /// A fix farther than `jumpFactor × its accuracy` from the running mean resets the sums (moving).
    public static let jumpFactor: Double = 3
    /// Auto-zoom ranges (m): the smallest one containing the closest keyed friend.
    public static let rangesM: [Double] = [25, 50, 100, 250]
    /// RSSI-only friends closer than this, or a GPS distance ≤ the halo, switch Find to "warmer / colder".
    public static let warmerColderMaxM: Double = 10
    /// Find: haptic tick for every 2 m of approach.
    public static let hapticStepM: Double = 2
    /// FIELD-LOC-FAR: an RSSI stronger than this (dBm) proves the phones are next to each other, so it
    /// overrides a far GPS distance computed from poor indoor accuracy. -65 dBm ≈ 1-2 m on a phone radio.
    public static let strongRssiDbm: Double = -65

    public struct Fix: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        /// Unix seconds (local receive clock for a friend's fix, CLLocation timestamp for mine).
        public var t: Double

        public init(latitude: Double, longitude: Double, accuracyM: Double, t: Double) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.t = t
        }

        var isValid: Bool {
            latitude.isFinite && longitude.isFinite && accuracyM.isFinite && accuracyM > 0 && t.isFinite
        }
    }

    // MARK: - Smoothing (radar.mjs `smoothFixes`)

    public struct Smoothed: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        /// max(1/sqrt(Σw), newest accuracy), w = 1/acc².
        public var accuracyM: Double
        public var samples: Int
        public var reset: Bool
    }

    /// Valid fixes aged in [-10 s, maxAge] (default the 45 s peer TTL); the newest is the anchor and only fixes
    /// from the 10 s before it are averaged (w = 1/acc², in time order). A fix that jumps more than
    /// `3 × its accuracy` from the running mean resets the sums (moving). Accuracy = max(1/sqrt(Σw), newest acc):
    /// GPS errors over 10 s are correlated, so averaging never claims better than the newest fix.
    public static func smoothFixes(_ fixes: [Fix], now: Double, maxAgeSec: Double = peerFixTtlSec,
                                   windowSec: Double = smoothWindowSec) -> Smoothed? {
        let usable = fixes
            .filter { $0.isValid && now - $0.t >= -windowSec && now - $0.t <= maxAgeSec }
            .enumerated()
            .sorted { $0.element.t != $1.element.t ? $0.element.t < $1.element.t : $0.offset < $1.offset }
            .map(\.element)
        guard let newest = usable.last else { return nil }
        let recent = usable.filter { $0.t >= newest.t - windowSec }
        var sumW = 0.0, sumLat = 0.0, sumLon = 0.0
        var reset = false
        var current: (lat: Double, lon: Double)?
        for f in recent {
            if let c = current,
               RadarDirectionMath.haversineDistanceMeters(lat1: c.lat, lon1: c.lon, lat2: f.latitude, lon2: f.longitude)
                > jumpFactor * f.accuracyM {
                sumW = 0; sumLat = 0; sumLon = 0
                reset = true
            }
            let w = 1 / (f.accuracyM * f.accuracyM)
            sumW += w
            sumLat += w * f.latitude
            sumLon += w * f.longitude
            current = (sumLat / sumW, sumLon / sumW)
        }
        guard let c = current, sumW > 0 else { return nil }
        return Smoothed(latitude: c.lat, longitude: c.lon, accuracyM: max(1 / sumW.squareRoot(), newest.accuracyM),
                        samples: recent.count, reset: reset)
    }

    // MARK: - Plot

    public enum Precision: String, Equatable, Sendable {
        /// d > 2u: "12 m"
        case precise
        /// u < d ≤ 2u: "~12 m"
        case approximate
        /// d ≤ u: "close by (~u m)", point still at the GPS bearing, extra-faded halo
        case closeBy
    }

    public struct Plot: Equatable, Sendable {
        /// Absolute bearing from me to the friend (0 = North), from the smoothed positions.
        public var bearingDeg: Double
        /// Real distance (the reference's `trueDistanceM`); the view clamps to the rim beyond the range.
        public var distanceM: Double
        /// Uncertainty radius around the POINT: sqrt(own_acc² + peer_acc²) of the smoothed fixes. 0 for UWB.
        public var haloM: Double
        public var precision: Precision
        public var label: String
        /// Precision the raw GPS distance would give (FIELD-LOC-FAR keeps it for diagnostics).
        public var gpsPrecision: Precision? = nil
        public var gpsLabel: String? = nil
        /// True when a strong RSSI overrode a far GPS distance: `label` is then "close by (~rssi m)".
        public var rssiOverride: Bool = false
        /// Peer RSSI (dBm) that drove `rssiOverride`, nil when unknown.
        public var rssiDbm: Double? = nil
    }

    public static func uncertaintyM(ownAccuracyM: Double, peerAccuracyM: Double) -> Double {
        (ownAccuracyM * ownAccuracyM + peerAccuracyM * peerAccuracyM).squareRoot()
    }

    public static func precision(distanceM d: Double, haloM u: Double) -> Precision {
        if d > 2 * u { return .precise }
        if d > u { return .approximate }
        return .closeBy
    }

    /// Half away from zero, as JS `Math.round` for the non-negative values used here.
    public static func label(distanceM d: Double, haloM u: Double) -> String {
        switch precision(distanceM: d, haloM: u) {
        case .precise: return "\(Int(d.rounded())) m"
        case .approximate: return "~\(Int(d.rounded())) m"
        case .closeBy: return closeByLabel(u)
        }
    }

    /// "close by (~N m)" — the r6 close label, on the halo or on an overriding RSSI distance.
    public static func closeByLabel(_ nearM: Double) -> String {
        "close by (~\(Int(max(0, nearM).rounded())) m)"
    }

    /// Current own fix as the reference gets it (age ≤ 10 s required).
    public struct OwnNow: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        public var ageSec: Double
        public init(latitude: Double, longitude: Double, accuracyM: Double, ageSec: Double) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.ageSec = ageSec
        }
    }

    /// Port of `plotR6` (point branch): own fix ≤ 10 s and a peer fix (caller enforces 45 s BLE / 60 s NET) →
    /// point from the smoothed positions; nil → "Nearby, no direction" list. `history` excludes the current fix.
    /// `rssiDbm` is the peer's smoothed RSSI: stronger than `strongRssiDbm` it overrides a far GPS distance
    /// (FIELD-LOC-FAR) and the label becomes "close by" on `rssiDistanceM`.
    public static func plotGPS(now: Double, own: OwnNow?, peer: Fix?, ownHistory: [Fix] = [], peerHistory: [Fix] = [],
                               rssiDistanceM: Double? = nil, rssiDbm: Double? = nil,
                               peerMaxAgeSec: Double = peerFixTtlSec) -> Plot? {
        guard let own, var p = peer,
              own.latitude.isFinite, own.longitude.isFinite, own.accuracyM.isFinite, own.accuracyM > 0,
              own.ageSec.isFinite, own.ageSec >= 0, own.ageSec <= Radar3.ownFixMaxAgeSec
        else { return nil }
        if !p.t.isFinite { p.t = now }
        guard p.latitude.isFinite, p.longitude.isFinite, p.accuracyM.isFinite, p.accuracyM > 0,
              now - p.t >= -smoothWindowSec, now - p.t <= peerMaxAgeSec else { return nil }
        let ownFixes = ownHistory + [Fix(latitude: own.latitude, longitude: own.longitude, accuracyM: own.accuracyM,
                                         t: now - own.ageSec)]
        guard let o = smoothFixes(ownFixes, now: now, maxAgeSec: Radar3.ownFixMaxAgeSec),
              let f = smoothFixes(peerHistory + [p], now: now, maxAgeSec: peerMaxAgeSec) else { return nil }
        let d = RadarDirectionMath.haversineDistanceMeters(lat1: o.latitude, lon1: o.longitude, lat2: f.latitude, lon2: f.longitude)
        let bearing = RadarDirectionMath.initialBearingDegrees(lat1: o.latitude, lon1: o.longitude, lat2: f.latitude, lon2: f.longitude)
        let u = uncertaintyM(ownAccuracyM: o.accuracyM, peerAccuracyM: f.accuracyM)
        let gpsPrecision = precision(distanceM: d, haloM: u)
        let gpsLabel = label(distanceM: d, haloM: u)
        // FIELD-LOC-FAR: indoors both fixes can carry 50-100 m of accuracy and still claim a 100 m+
        // distance for a friend standing next to me. A strong RSSI is direct evidence of proximity, so it
        // wins over that distance and the label becomes "close by", never a far number.
        let rssiWins = (rssiDbm ?? -Double.infinity) > strongRssiDbm && gpsPrecision != .closeBy
        let nearM = max(0, rssiDistanceM ?? u)
        return Plot(bearingDeg: bearing, distanceM: d, haloM: u,
                    precision: rssiWins ? .closeBy : gpsPrecision,
                    label: rssiWins ? closeByLabel(nearM) : gpsLabel,
                    gpsPrecision: gpsPrecision, gpsLabel: gpsLabel,
                    rssiOverride: rssiWins, rssiDbm: rssiDbm?.isFinite == true ? rssiDbm : nil)
    }

    /// UWB point (RADAR-2 precedence UWB > GPS): exact, no halo.
    public static func plotUWB(bearingDeg: Double, distanceM: Double) -> Plot? {
        guard bearingDeg.isFinite, distanceM.isFinite, distanceM >= 0 else { return nil }
        return Plot(bearingDeg: RadarDirectionMath.normalizeDegrees(bearingDeg), distanceM: distanceM, haloM: 0,
                    precision: .precise, label: "\(Int(distanceM.rounded())) m")
    }

    // MARK: - Range, rim clamp

    /// Smallest of 25/50/100/250 m that contains `closestM` (250 when beyond, 25 when nobody is plotted).
    public static func pickRangeM(closestM: Double?) -> Double {
        guard let d = closestM, d.isFinite, d > 0 else { return rangesM[0] }
        return rangesM.first { d <= $0 } ?? rangesM[rangesM.count - 1]
    }

    /// Radius on screen; beyond the range the point sits on the rim (`clamped`).
    public static func screenRadius(distanceM: Double, rangeM: Double, maxRadius: Double) -> (radius: Double, clamped: Bool) {
        guard distanceM.isFinite, rangeM > 0 else { return (0, false) }
        if distanceM > rangeM { return (maxRadius, true) }
        return (max(0, distanceM) / rangeM * maxRadius, false)
    }

    /// "Nearby, no direction (~X m)" row text for an RSSI-only friend (reference list label).
    public static func listLabel(rssiDistanceM: Double?) -> String {
        guard let d = rssiDistanceM, d.isFinite else { return "Nearby, no direction" }
        return "Nearby, no direction (~\(Int(max(0, d).rounded())) m)"
    }

    // MARK: - Find mode helpers

    public enum Trend: String, Equatable, Sendable {
        case warmer, colder, steady
    }

    /// Warmer / colder from the Kalman-smoothed RSSI trend: compares the newest sample with the one ≥ `spanSec`
    /// earlier; ±1 dB dead band.
    public static func rssiTrend(_ samples: [(t: Double, rssi: Double)], spanSec: Double = 3) -> Trend {
        guard let last = samples.last,
              let past = samples.last(where: { last.t - $0.t >= spanSec }) else { return .steady }
        let delta = last.rssi - past.rssi
        if delta > 1 { return .warmer }
        if delta < -1 { return .colder }
        return .steady
    }

    /// Haptic every 2 m of approach: returns (fire, newAnchor). Moving away by more than 2 m re-anchors.
    public static func approachHaptic(distanceM: Double, anchorM: Double?) -> (fire: Bool, anchorM: Double?) {
        guard distanceM.isFinite else { return (false, anchorM) }
        guard let anchor = anchorM else { return (false, distanceM) }
        if distanceM <= anchor - hapticStepM { return (true, distanceM) }
        if distanceM > anchor + hapticStepM { return (false, distanceM) }
        return (false, anchor)
    }

    /// Find uses warmer / colder when close: d < 10 m or within the halo.
    public static func usesWarmerColder(distanceM: Double, haloM: Double) -> Bool {
        distanceM < warmerColderMaxM || distanceM <= haloM
    }
}
