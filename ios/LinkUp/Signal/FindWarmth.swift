import Foundation

/// FIND-WARMTH (d4b9c76f): the Find hot/cold state is a level by DISTANCE, never an RSSI trend.
/// Port of core/radar/warmth.mjs; replayed against core/radar/traces/warmth_vectors.json.
///
/// - Distance = best estimate (`bestDistance`): UWB, else GPS/fused outside its halo, else CAL-2 RSSI, else GPS.
/// - Level from the 2 s MEDIAN of that distance: Very hot ≤ 2 m, Hot ≤ 10, Warm ≤ 20, Cool ≤ 50, Cold > 50.
/// - Hysteresis: hotter at the nominal boundary; colder only past boundary + 1 m (2 / 10 m) or + 3 m (20 / 50 m).
/// - Trend is a small secondary arrow: |ΔRSSI_kalman| ≥ 3 dB between the newest sample and the newest one ≥ 4 s older,
///   and never during the first 6 s (inclusive) of a Find session (CAL-2 Kalman warm-up).
public enum FindWarmth {
    public enum Level: Int, CaseIterable, Equatable, Sendable {
        case veryHot = 0, hot, warm, cool, cold

        /// Wire-free name, as in the vectors (`very_hot` …).
        public var name: String {
            switch self {
            case .veryHot: return "very_hot"
            case .hot: return "hot"
            case .warm: return "warm"
            case .cool: return "cool"
            case .cold: return "cold"
            }
        }
    }

    public enum Trend: String, Equatable, Sendable {
        case closer, farther
    }

    public enum Source: String, Equatable, Sendable {
        case uwb, gps, rssi
    }

    public static let boundariesM: [Double] = [2, 10, 20, 50]
    public static let hysteresisM: [Double] = [1, 1, 3, 3]
    public static let medianWindowSec: Double = 2
    public static let trendMinSpanSec: Double = 4
    public static let trendMinDeltaDb: Double = 3
    public static let trendWarmupSec: Double = 6
    public static let trendKeepSec: Double = 10

    public static func nominalLevel(distanceM: Double) -> Level {
        let d = max(0, distanceM)
        for (i, b) in boundariesM.enumerated() where d <= b {
            return Level(rawValue: i) ?? .cold
        }
        return .cold
    }

    /// Level with hysteresis; a non-finite distance keeps `previous`.
    public static func level(distanceM: Double, previous: Level?) -> Level? {
        guard distanceM.isFinite else { return previous }
        let nominal = nominalLevel(distanceM: distanceM)
        guard let previous else { return nominal }
        if nominal.rawValue <= previous.rawValue { return nominal }
        let d = max(0, distanceM)
        var level = previous.rawValue
        while level < boundariesM.count, d > boundariesM[level] + hysteresisM[level] { level += 1 }
        return Level(rawValue: level)
    }

    /// Median of finite, non-negative distances with t in [now − 2 s, now]; nil when none.
    public static func medianDistanceM(_ samples: [(t: Double, d: Double)], now: Double) -> Double? {
        let ds = samples
            .filter { $0.t.isFinite && $0.d.isFinite && $0.d >= 0 && now - $0.t >= 0 && now - $0.t <= medianWindowSec }
            .map(\.d)
            .sorted()
        guard !ds.isEmpty else { return nil }
        let mid = ds.count / 2
        return ds.count % 2 == 1 ? ds[mid] : (ds[mid - 1] + ds[mid]) / 2
    }

    public static func trend(_ samples: [(t: Double, rssi: Double)]) -> Trend? {
        guard samples.count >= 2, let last = samples.last, last.t.isFinite, last.rssi.isFinite else { return nil }
        guard let past = samples.dropLast().last(where: {
            $0.t.isFinite && $0.rssi.isFinite && last.t - $0.t >= trendMinSpanSec
        }) else { return nil }
        let delta = last.rssi - past.rssi
        if delta >= trendMinDeltaDb { return .closer }
        if delta <= -trendMinDeltaDb { return .farther }
        return nil
    }

    public static func bestDistance(uwbM: Double?, gpsDistanceM: Double?, gpsHaloM: Double?,
                                    rssiDistanceM: Double?) -> (distanceM: Double, source: Source)? {
        if let u = uwbM, u.isFinite, u >= 0 { return (u, .uwb) }
        let gps = gpsDistanceM.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let halo = gpsHaloM.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        if let g = gps, g > halo { return (g, .gps) }
        if let r = rssiDistanceM, r.isFinite, r >= 0 { return (r, .rssi) }
        if let g = gps { return (g, .gps) }
        return nil
    }

    public struct Output: Equatable, Sendable {
        public var level: Level?
        public var medianM: Double?
        public var trend: Trend?
        /// The level changed from a previous non-nil level (one haptic per change).
        public var changed: Bool
    }

    /// Per-friend tracker state (RAM only).
    public struct Tracker: Sendable {
        public private(set) var samples: [(t: Double, d: Double)] = []
        public private(set) var rssi: [(t: Double, rssi: Double)] = []
        public private(set) var level: Level?
        /// Time of the first step of this Find session (trend warm-up).
        public private(set) var startedAt: Double?
        public private(set) var last: Output?

        public init() {}

        @discardableResult
        public mutating func step(now: Double, distanceM: Double?, rssi kalmanRssi: Double?) -> Output {
            samples.removeAll { !(now - $0.t >= 0 && now - $0.t <= FindWarmth.medianWindowSec) }
            if let d = distanceM, d.isFinite, d >= 0 { samples.append((now, d)) }
            rssi.removeAll { !(now - $0.t >= 0 && now - $0.t <= FindWarmth.trendKeepSec) }
            if let r = kalmanRssi, r.isFinite { rssi.append((now, r)) }
            let median = FindWarmth.medianDistanceM(samples, now: now)
            let newLevel = FindWarmth.level(distanceM: median ?? .nan, previous: level)
            let changed = level != nil && newLevel != nil && newLevel != level
            level = newLevel
            let started = startedAt ?? now
            startedAt = started
            let warmedUp = now - started > FindWarmth.trendWarmupSec
            let out = Output(level: newLevel, medianM: median, trend: warmedUp ? FindWarmth.trend(rssi) : nil,
                             changed: changed)
            last = out
            return out
        }
    }
}
