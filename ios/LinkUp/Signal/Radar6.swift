import Foundation

/// RADAR r6 (SPEC_CHANGE #6814, core task 2c543821, iOS task 9ba33e47): a friend with a GPS fix is a point on
/// the radar, with an uncertainty halo around the point. RADAR-PRECISION (5151407c, human lead approved): the
/// point is drawn at its bearing only when `bearingKnown`; otherwise on the centre "direction unknown" marker.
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
    /// RSSI at most this old (s) may contradict GPS (LOC-FAR 6db53ab1).
    public static let closeRssiMaxAgeSec: Double = 10
    /// RADAR-PRECISION F1 (5151407c): RSSI as a physical upper bound on distance,
    /// dMax = 10^((tx − r + margin) / (10 nMin)); −75 dBm → ~24 m (core `RADAR6.rssiBound*`).
    public static let rssiBoundTxDbm: Double = -59
    public static let rssiBoundNMin: Double = 1.6
    public static let rssiBoundMarginDb: Double = 6
    /// Hysteresis: enter after this many consecutive contradicted ticks …
    public static let contradictEnterTicks = 2
    /// … leave only when the last contradiction is older than this (s).
    public static let contradictExitSec: Double = 10
    /// F2: a GPS bearing needs both smoothed accuracies ≤ this (m) …
    public static let bearingMaxAccuracyM: Double = 20
    /// … and a compass heading accuracy within 0…this (deg).
    public static let compassMaxAccuracyDeg: Double = 45
    /// F3: an RSSI distance below this (m) is never printed as a number.
    public static let rssiNumberMinM: Double = 5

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
        /// d ≤ u: "close by" (no number: the halo is an uncertainty, not a distance), no bearing
        case closeBy
    }

    public struct Plot: Equatable, Sendable {
        /// Absolute bearing from me to the friend (0 = North), from the smoothed positions.
        public var bearingDeg: Double
        /// Real distance (the reference's `trueDistanceM`); the view clamps to the rim beyond the range.
        public var distanceM: Double
        /// Uncertainty radius around the POINT: sqrt(own_acc² + peer_acc²) of the smoothed fixes. For UWB it is
        /// `distanceM · tan σ` when the bearing sigma is known (`plotUWB(bearingSigmaDeg:)`), 0 without one.
        public var haloM: Double
        public var precision: Precision
        public var label: String
        /// LOC-FAR: true when a strong fresh BLE RSSI replaced a far GPS distance (`distanceM` = RSSI distance).
        public var rssiOverride: Bool = false
        /// LOC-FAR: the GPS-to-GPS distance of the smoothed fixes (= reference `trueDistanceM`), nil for UWB.
        public var gpsDistanceM: Double? = nil
        /// RADAR-PRECISION F2: the direction can be known (GPS d > 2u with both acc ≤ 20 m, not contradicted,
        /// compass usable; or a UWB direction). False → draw on the centre "direction unknown" marker, no arrow.
        public var bearingKnown: Bool = true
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
        case .closeBy: return "close by"
        }
    }

    /// F3: label for an RSSI distance: unknown or < 5 m → "close by", else "~N m".
    public static func rssiLabel(_ d: Double?) -> (precision: Precision, label: String) {
        guard let d, d >= rssiNumberMinM else { return (.closeBy, "close by") }
        return (.approximate, "~\(Int(d.rounded())) m")
    }

    /// F1: largest distance (m) physically compatible with this RSSI (NaN when not finite).
    public static func rssiUpperBoundM(_ rssiDbm: Double) -> Double {
        guard rssiDbm.isFinite else { return .nan }
        return pow(10, (rssiBoundTxDbm - rssiDbm + rssiBoundMarginDb) / (10 * rssiBoundNMin))
    }

    /// F1 instantaneous rule: fresh RSSI (0…10 s) whose upper bound is below the GPS distance.
    public static func rssiContradictsGps(gpsDistanceM: Double, rssiDbm: Double?, rssiAgeSec: Double?) -> Bool {
        guard gpsDistanceM.isFinite, let rssi = rssiDbm, rssi.isFinite,
              let age = rssiAgeSec, age.isFinite, age >= 0, age <= closeRssiMaxAgeSec else { return false }
        return gpsDistanceM > rssiUpperBoundM(rssi)
    }

    /// F1 hysteresis per friend (core `rssiContradictionStep`), one step per radar tick.
    public struct ContradictionState: Equatable, Sendable {
        public var active = false
        public var streak = 0
        public var lastAt: Double?
        public init(active: Bool = false, streak: Int = 0, lastAt: Double? = nil) {
            self.active = active
            self.streak = streak
            self.lastAt = lastAt
        }

        public func step(now: Double, contradicted: Bool) -> ContradictionState {
            if contradicted {
                let s = streak + 1
                return ContradictionState(active: active || s >= Radar6.contradictEnterTicks, streak: s, lastAt: now)
            }
            let keep = active && lastAt.map { now - $0 <= Radar6.contradictExitSec } == true
            return ContradictionState(active: keep, streak: 0, lastAt: keep ? lastAt : nil)
        }
    }

    /// F2: unknown compass accuracy (nil) counts as usable; else 0…45°.
    public static func compassOk(_ headingAccuracyDeg: Double?) -> Bool {
        guard let a = headingAccuracyDeg else { return true }
        return a.isFinite && a >= 0 && a <= compassMaxAccuracyDeg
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
                               rssiAgeSec: Double? = nil, rssiDistanceM: Double? = nil,
                               rssiContradicted: Bool? = nil, headingAccuracyDeg: Double? = nil) -> Plot? {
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
        let contradicted = rssiContradicted ?? rssiContradictsGps(gpsDistanceM: d, rssiDbm: rssiDbm, rssiAgeSec: rssiAgeSec)
        if contradicted {
            // LOC-FAR + F1: an indoor GPS can be confidently wrong by 100+ m; the BLE signal bounds the distance.
            let r = rssiDistanceM.flatMap { $0.isFinite ? Swift.max(0, $0) : nil }
            let l = rssiLabel(r)
            return Plot(bearingDeg: bearing, distanceM: r ?? 0, haloM: u, precision: l.precision, label: l.label,
                        rssiOverride: true, gpsDistanceM: d, bearingKnown: false)
        }
        let known = d > 2 * u && o.accuracyM <= bearingMaxAccuracyM && f.accuracyM <= bearingMaxAccuracyM &&
            compassOk(headingAccuracyDeg)
        return Plot(bearingDeg: bearing, distanceM: d, haloM: u, precision: precision(distanceM: d, haloM: u),
                    label: label(distanceM: d, haloM: u), gpsDistanceM: d, bearingKnown: known)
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
                "rssi_override": plot.rssiOverride ? "true" : "false",
                "bearing": plot.bearingKnown ? "true" : "false"]
    }

    // MARK: - UWB halo from the bearing sigma

    /// The clamp `uwbHaloM` puts on the sigma: `tan` is finite and positive only below 90°, so a sigma is squeezed
    /// into `0…uwbMaxSigmaDeg` before it reaches the tangent (120° would give a *negative* halo, 90° an infinite
    /// one). The clamp is on the ANGLE, never on the halo: capping `haloM` itself would shrink `atan(u / d)` and
    /// could hand an arrow to a fix whose sigma says the direction is not knowable.
    public static let uwbMaxSigmaDeg: Double = 88

    /// The halo a UWB point has to carry for `FindCompass` to treat its bearing as honest: `d · tan σ`, so that
    /// `FindCompass.wedgeDeg` (`atan(u / d)`) *is* the sigma and the #9044 ≤ 25° wedge rule gates a UWB arrow
    /// exactly as it gates a GPS one.
    ///
    /// `nil` sigma (no measured angular uncertainty) → `0`, the value this app has always used, so a caller that
    /// has no sigma keeps the historical plot byte for byte. A non-finite sigma or distance is refused (`nil`):
    /// a halo invented from a nonsense uncertainty is worse than no plot.
    public static func uwbHaloM(distanceM: Double, bearingSigmaDeg: Double?) -> Double? {
        guard let sigma = bearingSigmaDeg else { return 0 }
        guard distanceM.isFinite, distanceM >= 0, sigma.isFinite else { return nil }
        let clampedDeg = min(uwbMaxSigmaDeg, max(0, sigma))
        return distanceM * tan(clampedDeg * .pi / 180)
    }

    /// UWB point (RADAR-2 precedence UWB > GPS): the distance is the OS's own, so there is no GPS-style error bar
    /// around it. The *bearing* still has an uncertainty when one was measured (`bearingSigmaDeg`), and that is
    /// what `haloM` carries now — a flat 0 was a zero-width cone, so the ≤ 25° arrow rule could never refuse a
    /// UWB arrow. Without a sigma this is exactly the point it has always been (`haloM: 0`, `precise`, "N m").
    public static func plotUWB(bearingDeg: Double, distanceM: Double, bearingSigmaDeg: Double? = nil) -> Plot? {
        guard bearingDeg.isFinite, distanceM.isFinite, distanceM >= 0 else { return nil }
        guard let halo = uwbHaloM(distanceM: distanceM, bearingSigmaDeg: bearingSigmaDeg) else { return nil }
        return Plot(bearingDeg: RadarDirectionMath.normalizeDegrees(bearingDeg), distanceM: distanceM, haloM: halo,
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

    /// RADAR-PRECISION N1: Bluetooth row text under the radar / in Conversations. CAL-2's band text prints meters
    /// only inside Very close ("Very close · About 1 m"); an RSSI distance below 5 m is never a number (F3), so that
    /// case reads "Close by". Other bands keep their word ("Nearby" / "Far" / "Not nearby").
    public static func peerRowText(proximityText: String, rssiDistanceM: Double?) -> String {
        if let d = rssiDistanceM, d.isFinite, max(0, d) < rssiNumberMinM, proximityText.contains("·") {
            return "Close by"
        }
        return proximityText
    }

    /// Row text for an RSSI-only friend (core `r6ListLabel`): < 5 m → "Close by, no direction" (F3).
    public static func listLabel(rssiDistanceM: Double?) -> String {
        guard let d = rssiDistanceM, d.isFinite else { return "Nearby, no direction" }
        let m = max(0, d)
        if m < rssiNumberMinM { return "Close by, no direction" }
        return "Nearby, no direction (~\(Int(m.rounded())) m)"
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
