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
    /// A fix farther than `jumpFactor × its accuracy` from the PREVIOUS ACCEPTED fix resets the sums (moving).
    public static let jumpFactor: Double = 3
    /// Auto-zoom ranges (m): the smallest one containing the closest keyed friend.
    public static let rangesM: [Double] = [25, 50, 100, 250]
    /// RSSI-only friends closer than this, or a GPS distance ≤ the halo, switch Find to "warmer / colder".
    public static let warmerColderMaxM: Double = 10
    /// Find: haptic tick for every 2 m of approach.
    public static let hapticStepM: Double = 2
    /// LOC-FAR (6db53ab1): a fresh Kalman RSSI strictly above this (dBm) means "next to you", whatever an
    /// indoor GPS says (core `RADAR6.closeRssiDbm`).
    public static let closeRssiDbm: Double = -65
    /// The RSSI must be at most this old (s) to override GPS.
    public static let closeRssiMaxAgeSec: Double = 10
    /// Only a GPS distance beyond this (m) is overridden; a near GPS point keeps its own distance.
    public static let closeRssiMinGpsM: Double = 10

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
    /// `3 × its accuracy` from the PREVIOUS ACCEPTED fix — not the running weighted mean — resets the sums
    /// (moving), and fixes discarded by a reset do not count towards `samples`. Accuracy =
    /// max(1/sqrt(Σw), newest acc): GPS errors over 10 s are correlated, so averaging never claims better
    /// than the newest fix.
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
        var samples = 0
        var reset = false
        var anchor: Fix? // previous ACCEPTED fix, not the running weighted mean
        for f in recent {
            if let a = anchor,
               RadarDirectionMath.haversineDistanceMeters(lat1: a.latitude, lon1: a.longitude,
                                                          lat2: f.latitude, lon2: f.longitude)
                > jumpFactor * f.accuracyM {
                sumW = 0; sumLat = 0; sumLon = 0
                samples = 0
                reset = true
            }
            let w = 1 / (f.accuracyM * f.accuracyM)
            sumW += w
            sumLat += w * f.latitude
            sumLon += w * f.longitude
            samples += 1
            anchor = f
        }
        guard sumW > 0 else { return nil }
        return Smoothed(latitude: sumLat / sumW, longitude: sumLon / sumW,
                        accuracyM: max(1 / sumW.squareRoot(), newest.accuracyM),
                        samples: samples, reset: reset)
    }

    /// Newest usable `t` in a fix history, or nil when the history has no timestamped fix (`newestFixAt`).
    private static func newestFixAt(_ history: [Fix]) -> Double? {
        var newest: Double?
        for f in history where f.t.isFinite {
            newest = newest.map { Swift.max($0, f.t) } ?? f.t
        }
        return newest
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
        /// LOC-FAR: true when a strong fresh BLE RSSI replaced a far GPS distance (`distanceM` = RSSI distance).
        public var rssiOverride: Bool = false
        /// LOC-FAR: the GPS-to-GPS distance of the smoothed fixes (= reference `trueDistanceM`), nil for UWB.
        public var gpsDistanceM: Double? = nil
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
        case .closeBy: return "close by (~\(Int(u.rounded())) m)"
        }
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
    /// A peer fix with no `t` (`rxAt`) is stamped with the newest `peerHistory.t` and rejected when the history
    /// has no timestamped fix either — falling back to `now` would keep a timestamp-less fix on the radar for ever.
    public static func plotGPS(now: Double, own: OwnNow?, peer: Fix?, ownHistory: [Fix] = [], peerHistory: [Fix] = [],
                               peerMaxAgeSec: Double = peerFixTtlSec, rssiDbm: Double? = nil,
                               rssiAgeSec: Double? = nil, rssiDistanceM: Double? = nil) -> Plot? {
        guard let own, let p = peer,
              own.latitude.isFinite, own.longitude.isFinite, own.accuracyM.isFinite, own.accuracyM > 0,
              own.ageSec.isFinite, own.ageSec >= 0, own.ageSec <= Radar3.ownFixMaxAgeSec
        else { return nil }
        // A peer fix with no rxAt must still AGE: use the newest history stamp, else reject the fix.
        let peerAt = p.t.isFinite ? p.t : newestFixAt(peerHistory)
        guard p.latitude.isFinite, p.longitude.isFinite, p.accuracyM.isFinite, p.accuracyM > 0,
              let peerAt, now - peerAt >= -smoothWindowSec, now - peerAt <= peerMaxAgeSec else { return nil }
        let ownFixes = ownHistory + [Fix(latitude: own.latitude, longitude: own.longitude, accuracyM: own.accuracyM,
                                         t: now - own.ageSec)]
        let peerFixes = peerHistory + [Fix(latitude: p.latitude, longitude: p.longitude, accuracyM: p.accuracyM,
                                           t: peerAt)]
        guard let o = smoothFixes(ownFixes, now: now, maxAgeSec: Radar3.ownFixMaxAgeSec),
              let f = smoothFixes(peerFixes, now: now, maxAgeSec: peerMaxAgeSec) else { return nil }
        let d = RadarDirectionMath.haversineDistanceMeters(lat1: o.latitude, lon1: o.longitude, lat2: f.latitude, lon2: f.longitude)
        let bearing = RadarDirectionMath.initialBearingDegrees(lat1: o.latitude, lon1: o.longitude, lat2: f.latitude, lon2: f.longitude)
        let u = uncertaintyM(ownAccuracyM: o.accuracyM, peerAccuracyM: f.accuracyM)
        if strongRssiOverridesGps(gpsDistanceM: d, rssiDbm: rssiDbm, rssiAgeSec: rssiAgeSec) {
            // LOC-FAR: an indoor GPS can be confidently wrong by 100+ m; a strong fresh BLE signal cannot.
            let r = rssiDistanceM.flatMap { $0.isFinite ? Swift.max(0, $0) : nil }
            return Plot(bearingDeg: bearing, distanceM: r ?? 0, haloM: u, precision: .closeBy,
                        label: r.map { "close by (~\(Int($0.rounded())) m)" } ?? "close by",
                        rssiOverride: true, gpsDistanceM: d)
        }
        return Plot(bearingDeg: bearing, distanceM: d, haloM: u, precision: precision(distanceM: d, haloM: u),
                    label: label(distanceM: d, haloM: u), gpsDistanceM: d)
    }

    // MARK: - LOC-FAR LOG-v1 radar_plot buckets (core RADAR_PLOT_LOG, LOC-FUSE §8)

    public static let logMeterBounds: [Double] = [2, 5, 10, 20, 50, 100, 250]
    public static let logMeterLabels = ["le2", "le5", "le10", "le20", "le50", "le100", "le250", "gt250"]
    public static let logRssiBounds: [Double] = [-55, -65, -75]
    public static let logRssiLabels = ["gt55", "gt65", "gt75", "le75"]
    /// At most one `radar_plot` per friend per this many seconds, unless the detail changes.
    public static let logMinIntervalSec: Double = 30

    /// Inclusive upper bounds; above the last bound → `gt250`; not finite / negative → `none`.
    public static func meterBucket(_ m: Double?) -> String {
        guard let m, m.isFinite, m >= 0 else { return "none" }
        guard let i = logMeterBounds.firstIndex(where: { m <= $0 }) else { return logMeterLabels[logMeterLabels.count - 1] }
        return logMeterLabels[i]
    }

    /// Strict lower bounds, strongest first; nil / not finite → `none`.
    public static func rssiBucket(_ dbm: Double?) -> String {
        guard let dbm, dbm.isFinite else { return "none" }
        guard let i = logRssiBounds.firstIndex(where: { dbm > $0 }) else { return logRssiLabels[logRssiLabels.count - 1] }
        return logRssiLabels[i]
    }

    /// core `radarPlotLogDetail`: `freshRssiDbm` only when the RSSI is at most 10 s old.
    public static func logDetail(_ plot: Plot, freshRssiDbm: Double?) -> [String: String] {
        let kind: String
        switch plot.precision {
        case .precise: kind = "exact"
        case .approximate: kind = "approx"
        case .closeBy: kind = "close"
        }
        return ["halo_b": meterBucket(plot.haloM), "gps_dist_b": meterBucket(plot.gpsDistanceM),
                "rssi_b": rssiBucket(freshRssiDbm), "label": kind,
                "rssi_override": plot.rssiOverride ? "true" : "false"]
    }

    /// LOC-FAR (core `strongRssiOverridesGps`): RSSI > -65 dBm (strict), 0 ≤ age ≤ 10 s, GPS distance > 10 m.
    public static func strongRssiOverridesGps(gpsDistanceM: Double, rssiDbm: Double?, rssiAgeSec: Double?) -> Bool {
        guard gpsDistanceM.isFinite, gpsDistanceM > closeRssiMinGpsM,
              let rssi = rssiDbm, rssi.isFinite, rssi > closeRssiDbm,
              let age = rssiAgeSec, age.isFinite, age >= 0, age <= closeRssiMaxAgeSec else { return false }
        return true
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
