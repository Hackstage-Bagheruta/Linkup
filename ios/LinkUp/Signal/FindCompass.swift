import Foundation

/// FIND-COMPASS (877f0fd0 spec, a72003be iOS): the Find screen for ONE friend. Port of `core/radar/compass.mjs`
/// `findCompassState`, replayed 1:1 by `FindCompassVectorTests` against `core/radar/traces/compass_vectors.json`.
///
/// The rule: **the arrow is shown only when the bearing is known** (F2 `plot.bearingKnown` + a usable heading at
/// the moment of drawing). Otherwise `lookAround` (the UI pairs it with FIND-WARMTH) or `noData`. Never an
/// invented arrow. Hysteresis: enter after 2 good ticks, leave after 5 s without one; what is held is the ABSOLUTE
/// bearing re-projected onto the CURRENT heading (REQ-4). See docs/spec/FIND-COMPASS.md.
public enum FindCompass {
    /// Consecutive ticks with a usable bearing before the arrow appears.
    public static let arrowEnterTicks = 2
    /// Seconds without a usable bearing before the arrow is replaced by "Look around" (held in between).
    public static let arrowExitSec: Double = 5
    /// The arrow needs a current heading; unknown accuracy (nil) counts as usable (F2 rule).
    public static let maxHeadingAccuracyDeg: Double = Radar6.compassMaxAccuracyDeg
    /// #9044 (human lead 2026-12-13): the arrow is a ±sigma wedge, sigma = atan(u/d); wider than this → no arrow.
    public static let maxWedgeDeg: Double = 25
    public static let bandRightHereM: Double = 2
    public static let bandNearbyM: Double = 10
    public static let bandSameAreaM: Double = 25
    public static let poorHaloM: Double = 25

    public enum DistanceWording {
        public static let rightHere = "right here"
        public static let nearby = "nearby"
        public static let sameArea = "same area"
        public static let uncertain = "distance uncertain"
    }

    /// Contract spellings (frozen): `arrow` · `look_around` · `no_data`.
    public enum Mode: String, Equatable, Sendable, CaseIterable {
        case arrow
        case lookAround = "look_around"
        case noData = "no_data"
    }

    /// RAM-only state, one per selected friend; thread the returned `state` back in as `prev` on the next tick.
    public struct State: Equatable, Sendable {
        public var mode: Mode = .noData
        public var knownStreak: Int = 0
        public var lastKnownAt: Double?
        /// ABSOLUTE bearing (degrees from true north) of the last usable-bearing tick — never the drawn angle.
        public var lastBearingDeg: Double?

        public init(mode: Mode = .noData, knownStreak: Int = 0, lastKnownAt: Double? = nil, lastBearingDeg: Double? = nil) {
            self.mode = mode
            self.knownStreak = knownStreak
            self.lastKnownAt = lastKnownAt
            self.lastBearingDeg = lastBearingDeg
        }
    }

    /// The r6 plot of the selected friend, as the reference sees it: a `point` (`plotR6` / `Radar6.Plot`) or a
    /// `list` row (`r6ListLabel`, no geometry).
    public struct PlotInput: Equatable, Sendable {
        public enum Kind: String, Equatable, Sendable { case point, list }
        public var kind: Kind
        public var bearingDeg: Double
        public var bearingKnown: Bool
        public var distanceM: Double?
        public var haloM: Double?
        public var label: String?
        /// True iff this distance came from Bluetooth RSSI (`DistanceProvenance.rssi`). Find refuses to hold an arrow
        /// across a gap for an RSSI-derived distance; a measured UWB row must never set it
        /// (`UWBFindDistance.canHoldArrow`, FIND-DISTANCE-TRUTH).
        public var rssiOverride: Bool
        /// GPS-to-GPS distance (reference `trueDistanceM`); nil → `distanceM`. Feeds the #9044 bands and wedge.
        public var trueDistanceM: Double?
        /// FIND-DISTANCE-TRUTH (task 727cf0a4): the **measured** distance as user copy — metres, one decimal, no
        /// sigma (`UWBFindDistance.copy`). Nil for a plot that did not come from a UWB measurement.
        ///
        /// This is a number next to the band wording, not a replacement for it: `distanceText` keeps the frozen
        /// #9044/F3 copy the vector replay pins, and a caller shows both.
        public var measuredText: String?

        public init(kind: Kind, bearingDeg: Double = .nan, bearingKnown: Bool = false, distanceM: Double? = nil,
                    haloM: Double? = nil, label: String? = nil, rssiOverride: Bool = false, trueDistanceM: Double? = nil,
                    measuredText: String? = nil) {
            self.trueDistanceM = trueDistanceM
            self.kind = kind
            self.bearingDeg = bearingDeg
            self.bearingKnown = bearingKnown
            self.distanceM = distanceM
            self.haloM = haloM
            self.label = label
            self.rssiOverride = rssiOverride
            self.measuredText = measuredText
        }

        /// A point from the r6 plot (GPS / fused / UWB).
        public init(point p: Radar6.Plot) {
            self.init(kind: .point, bearingDeg: p.bearingDeg, bearingKnown: p.bearingKnown, distanceM: p.distanceM,
                      haloM: p.haloM, label: p.label, rssiOverride: p.rssiOverride,
                      trueDistanceM: p.gpsDistanceM ?? p.distanceM)
        }

        /// A Bluetooth-only list row (core `plotR6` list branch): distance = max(0, RSSI distance) or nil.
        public static func list(rssiDistanceM: Double?) -> PlotInput {
            let d = rssiDistanceM.flatMap { $0.isFinite ? Swift.max(0, $0) : nil }
            return PlotInput(kind: .list, distanceM: d, label: Radar6.listLabel(rssiDistanceM: rssiDistanceM))
        }
    }

    public struct Output: Equatable, Sendable {
        public var mode: Mode
        /// Degrees clockwise from straight ahead, [0, 360); non-nil iff `mode == .arrow`.
        public var arrowDeg: Double?
        /// The plot's own label verbatim (F3); nil only when there is no plot.
        public var label: String?
        /// `plot.haloM` for a point, nil for a list row / no plot.
        public var precisionM: Double?
        /// #9044 honest distance copy (`distanceText`): "~N m" / bands / "distance uncertain"; list row = its label.
        public var distanceText: String? = nil
        /// FIND-DISTANCE-TRUTH: the measured UWB metres as user copy (`~2.3 m`, or `~2.3 m · 6 s old`), or nil when
        /// the plot did not come from a UWB measurement. Shown next to `distanceText`, never instead of it.
        public var measuredText: String? = nil
        /// #9044 wedge half-angle (deg) while an arrow is shown; nil otherwise.
        public var wedgeDeg: Double? = nil
        public var state: State
    }

    /// #9044 `core/radar/compass.mjs distanceText`: never "close by" for a GPS error bar.
    public static func distanceText(_ plot: PlotInput?) -> String? {
        guard let plot else { return nil }
        guard plot.kind == .point else { return plot.label }
        guard let d = plot.trueDistanceM ?? plot.distanceM, d.isFinite, let u = plot.haloM, u.isFinite else {
            return DistanceWording.uncertain
        }
        if d > 2 * u { return "~\(Int(d.rounded(.toNearestOrAwayFromZero))) m" }
        if u > poorHaloM { return DistanceWording.uncertain }
        let upper = d + u
        if upper <= bandRightHereM { return DistanceWording.rightHere }
        if upper <= bandNearbyM { return DistanceWording.nearby }
        if upper <= bandSameAreaM { return DistanceWording.sameArea }
        return DistanceWording.uncertain
    }

    /// #9044 `wedgeDeg`: atan(u/d) in degrees, 0.1° half away from zero; nil without geometry.
    public static func wedgeDeg(_ plot: PlotInput?) -> Double? {
        guard let plot, plot.kind == .point, let d = plot.trueDistanceM ?? plot.distanceM, let u = plot.haloM,
              d.isFinite, u.isFinite, d > 0, u >= 0 else { return nil }
        let s = atan(u / d) * 180 / .pi
        return (s * 10 + 0.5).rounded(.down) / 10
    }

    /// F2 compass rule (mirrors `Radar6.compassOk`) plus a finite heading.
    static func headingUsable(_ headingDeg: Double?, _ headingAccuracyDeg: Double?) -> Bool {
        guard let h = headingDeg, h.isFinite else { return false }
        guard let a = headingAccuracyDeg else { return true }
        return a.isFinite && a >= 0 && a <= maxHeadingAccuracyDeg
    }

    /// One Find tick for the selected friend (call once per radar tick, not per redraw).
    public static func step(plot: PlotInput?, headingDeg: Double?, headingAccuracyDeg: Double?,
                            prev: State = State(), now: Double = 0) -> Output {
        let t = now.isFinite ? now : 0

        // Nothing to point at: no plot, or a list row whose distance is unknown. Never latched.
        guard let plot, !(plot.kind == .list && plot.distanceM == nil) else {
            return Output(mode: .noData, arrowDeg: nil, label: plot?.label, precisionM: nil,
                          distanceText: plot?.label, measuredText: plot?.measuredText, wedgeDeg: nil,
                          state: State(mode: .noData, knownStreak: 0, lastKnownAt: nil, lastBearingDeg: nil))
        }

        let isPoint = plot.kind == .point
        let headingOk = headingUsable(headingDeg, headingAccuracyDeg)
        let wedge = wedgeDeg(plot)
        let text = distanceText(plot)
        let bearingKnown = isPoint && plot.bearingKnown && headingOk && (wedge.map { $0 <= maxWedgeDeg } ?? false)
        let label = plot.label
        let precisionM: Double? = isPoint ? plot.haloM.flatMap { $0.isFinite ? $0 : nil } : nil

        if bearingKnown, let heading = headingDeg {
            let knownStreak = prev.knownStreak + 1
            let arrowDeg = RadarDirectionMath.normalizeDegrees(plot.bearingDeg - heading)
            let showArrow = prev.mode == .arrow || knownStreak >= arrowEnterTicks
            let mode: Mode = showArrow ? .arrow : .lookAround
            return Output(mode: mode, arrowDeg: showArrow ? arrowDeg : nil, label: label, precisionM: precisionM,
                          distanceText: text, measuredText: plot.measuredText, wedgeDeg: showArrow ? wedge : nil,
                          state: State(mode: mode, knownStreak: knownStreak, lastKnownAt: t,
                                       lastBearingDeg: plot.bearingDeg))
        }

        // Bearing lost: hold only a POINT with a usable compass and a distance that is not an RSSI estimate
        // (REQ-1..3). The rule lives in `UWBFindDistance.canHoldArrow` so FIND-DISTANCE-TRUTH can test it: a measured
        // UWB row is not RSSI-derived, so it holds (the bug this replaces marked it `rssiOverride: true` and lost it).
        let canHold = UWBFindDistance.canHoldArrow(isPoint: isPoint, headingUsable: headingOk,
                                                  distanceCameFromRSSI: plot.rssiOverride)
        let lastKnownAt = prev.lastBearingDeg != nil ? prev.lastKnownAt : nil
        if canHold, prev.mode == .arrow, let at = lastKnownAt, t - at <= arrowExitSec,
           let held = prev.lastBearingDeg, let heading = headingDeg {
            // REQ-4: held ABSOLUTE bearing seen from the CURRENT heading.
            return Output(mode: .arrow, arrowDeg: RadarDirectionMath.normalizeDegrees(held - heading), label: label,
                          precisionM: precisionM, distanceText: text, measuredText: plot.measuredText, wedgeDeg: wedge,
                          state: State(mode: .arrow, knownStreak: 0, lastKnownAt: prev.lastKnownAt, lastBearingDeg: held))
        }
        return Output(mode: .lookAround, arrowDeg: nil, label: label, precisionM: precisionM,
                      distanceText: text, measuredText: plot.measuredText, wedgeDeg: nil,
                      state: State(mode: .lookAround, knownStreak: 0, lastKnownAt: nil, lastBearingDeg: nil))
    }

    /// Screen angle between ticks: the tick decides the MODE (hysteresis runs on radar ticks), the needle follows
    /// the live heading by re-projecting the absolute bearing the tick held (`state.lastBearingDeg`) — the same
    /// REQ-4 projection the tick itself uses. Nil unless the tick reported `arrow` AND the live heading is usable
    /// right now: a missing or bad compass is never covered by a held angle (REQ-1), so there is no fallback.
    public static func liveArrowDeg(_ out: Output, headingDeg: Double?, headingAccuracyDeg: Double?) -> Double? {
        guard out.mode == .arrow else { return nil }
        guard let bearing = out.state.lastBearingDeg, let h = headingDeg,
              headingUsable(h, headingAccuracyDeg) else { return nil }
        return RadarDirectionMath.normalizeDegrees(bearing - h)
    }

    /// What the Find screen draws. `arrow` carries the live angle and exists only when the tick said `arrow` and
    /// `liveArrowDeg` is non-nil; an arrow tick whose compass went bad since is drawn as `lookAround` (REQ-1).
    public enum Screen: Equatable, Sendable {
        case arrow(deg: Double)
        case lookAround
        case noData
    }

    /// `out` nil = no tick yet for this Find session: `lookAround` while a friend is known, else `noData`.
    public static func screen(_ out: Output?, hasFriend: Bool, headingDeg: Double?, headingAccuracyDeg: Double?) -> Screen {
        guard let out else { return hasFriend ? .lookAround : .noData }
        switch out.mode {
        case .arrow:
            if let deg = liveArrowDeg(out, headingDeg: headingDeg, headingAccuracyDeg: headingAccuracyDeg) {
                return .arrow(deg: deg)
            }
            return .lookAround
        case .lookAround: return .lookAround
        case .noData: return .noData
        }
    }
}
