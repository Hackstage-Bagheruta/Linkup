import Foundation

/// LOC-FUSE (docs/spec/LOC-FUSE.md, core task 53563268): one friend fix from up to three location methods,
/// with outlier rejection. Pure port of `core/radar/fuse.mjs`; replays `core/radar/traces/fuse_vectors.json`
/// in `LocFuseVectorTests`.
///
/// Methods (per friend), `source` strings are the reference's and never reach the wire:
///   A `ble`  — the friend's own GPS over BLE, RADAR-3 `LOC` (45 s TTL, `Radar6.peerFixTtlSec`)
///   B `net`  — the same fix through the NET-LOC mailbox (60 s TTL, `Radar3.netFixMaxAgeSec`)
///   C `rssi` — finder-side estimate from RSSI, LOC-RSSI-EST walk-aperture (10 s TTL)
///
/// No wire-format change: `used` / `rejected` are method names, never sent anywhere.
public enum LocFuse {
    /// Outlier gate: a source is out when `dist(source, centre) > k · sqrt(acc_s² + acc_centre²)`.
    public static let k: Double = 2.5
    /// Per-method expiry in seconds, from the r6 / RADAR-3 contracts (a `rssi` estimate lives 10 s).
    public static let ttlSec: [String: Double] = [
        Method.ble: Radar6.peerFixTtlSec,
        Method.net: Double(Radar3.netFixMaxAgeSec),
        Method.rssi: 10,
    ]
    /// A fix whose `at` is at most this far in the future is clock skew, not a bad source.
    public static let futureToleranceSec: Double = Radar6.smoothWindowSec

    /// The three method names of LOC-FUSE §1. One string per method, exactly as the reference uses them.
    public enum Method {
        public static let ble = "ble"
        public static let net = "net"
        public static let rssi = "rssi"
    }

    /// One method's fix for one friend. `at` is the local (finder) receive time in seconds, the same clock
    /// as the `now` passed to `fuse`; one entry per method (the first entry of a method wins).
    public struct Source: Equatable, Sendable {
        /// `Method.ble` / `Method.net` / `Method.rssi`; an unknown name is ignored, never fused blind.
        public var source: String
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        /// Local receive time in seconds.
        public var at: Double

        public init(source: String, latitude: Double, longitude: Double, accuracyM: Double, at: Double) {
            self.source = source
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.at = at
        }
    }

    /// The fused fix. `used` / `rejected` keep the input order (LOC-FUSE §4).
    public struct Fused: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        /// `max(1/√Σw, min(acc_kept))`: never better than the best single method.
        public var accuracyM: Double
        public var used: [String]
        public var rejected: [String]
        /// `true` only when fewer than 2 methods corroborate (two contradictory, or three that agree with nobody).
        public var conflict: Bool

        public init(latitude: Double, longitude: Double, accuracyM: Double,
                    used: [String], rejected: [String], conflict: Bool) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.used = used
            self.rejected = rejected
            self.conflict = conflict
        }
    }

    // MARK: - Fuse

    /// Fuses one friend's location methods into a single fix (LOC-FUSE §3), or `nil` when no method has a
    /// usable, unexpired fix — nothing is better than a stale fix. `k` overrides the outlier gate.
    public static func fuse(_ sources: [Source], now: Double, k: Double? = nil) -> Fused? {
        let gate: Double
        if let k, k.isFinite, k > 0 { gate = k } else { gate = Self.k }

        var valid: [Source] = []
        for s in sources {
            // Unknown method (or a future one): ignored, never fused blind.
            guard let ttl = ttlSec[s.source] else { continue }
            let lat = s.latitude, lon = s.longitude, accM = s.accuracyM, at = s.at
            guard lat.isFinite, lon.isFinite, accM.isFinite, at.isFinite else { continue }
            guard accM > 0, abs(lat) <= 90, abs(lon) <= 180 else { continue }
            // NaN ages (a non-finite `now`) fail both comparisons, as in the reference.
            let age = now - at
            guard !(age > ttl), !(age < -futureToleranceSec) else { continue }
            guard !valid.contains(where: { $0.source == s.source }) else { continue }
            valid.append(s)
        }
        if valid.isEmpty { return nil }
        if valid.count == 1 { return combine(valid, rejected: [], conflict: false) }

        // Robust centre first (a weighted median ignores a far source by construction), then one
        // refinement pass on the kept set so the gate is measured from the consensus, not from the cloud.
        var keptIdx = Array(valid.indices)
        var rejectedIdx: [Int] = []
        for _ in 0..<2 {
            let kept = keptIdx.map { valid[$0] }
            let centre = weightedCentre(kept)
            let accCentreM = centreAccuracyM(kept, centre: centre)
            rejectedIdx = valid.indices.filter { i in
                !keptIdx.contains(i) || isOutlier(valid[i], centre: centre, accCentreM: accCentreM, k: gate)
            }
            let next = valid.indices.filter { i in !rejectedIdx.contains(i) }
            if next.count == keptIdx.count { break }
            keptIdx = next
        }

        // Two contradictory methods (or three that agree with nobody): keep the more precise, flag it.
        if keptIdx.count < 2 {
            let winIdx = mostPreciseIndex(valid)
            let rejected = valid.indices.filter { $0 != winIdx }.map { valid[$0].source }
            return combine([valid[winIdx]], rejected: rejected, conflict: true)
        }
        return combine(keptIdx.map { valid[$0] }, rejected: rejectedIdx.map { valid[$0].source }, conflict: false)
    }

    /// The r6 hand-off: `Radar6.plotGPS` takes one peer fix, so it gets the fused fix instead of only the BLE
    /// one. `t = now` because `fuse` already applied the per-method TTLs (`peerMaxAgeSec` must not re-gate it).
    public static func peerFix(_ fused: Fused?, now: Double) -> Radar6.Fix? {
        guard let fused else { return nil }
        return Radar6.Fix(latitude: fused.latitude, longitude: fused.longitude,
                          accuracyM: fused.accuracyM, t: now)
    }

    /// `plotR6Fused` (LOC-FUSE §6): fuse the sources, then hand the fused fix to `Radar6.plotGPS`.
    /// Returns the fused fix and the r6 plot it produced (`plot` is `nil` when the friend falls to the
    /// "Nearby, no direction" list).
    public static func plotFused(_ sources: [Source], now: Double, own: Radar6.OwnNow?,
                                 ownHistory: [Radar6.Fix] = [], peerHistory: [Radar6.Fix] = [],
                                 k: Double? = nil, rssiDbm: Double? = nil, rssiAgeSec: Double? = nil,
                                 rssiDistanceM: Double? = nil) -> (fused: Fused?, plot: Radar6.Plot?) {
        let fused = fuse(sources, now: now, k: k)
        let plot = Radar6.plotGPS(now: now, own: own, peer: peerFix(fused, now: now),
                                 ownHistory: ownHistory, peerHistory: peerHistory,
                                 rssiDbm: rssiDbm, rssiAgeSec: rssiAgeSec, rssiDistanceM: rssiDistanceM)
        return (fused, plot)
    }

    // MARK: - Internals (LOC-FUSE §3, one-to-one with fuse.mjs)

    private static func weight(_ accuracyM: Double) -> Double { 1 / (accuracyM * accuracyM) }

    /// First value whose cumulative weight reaches half of the total (standard weighted median).
    private static func weightedMedian(_ pairs: [(value: Double, w: Double)]) -> Double {
        let sorted = pairs.enumerated().sorted { a, b in
            if a.element.value != b.element.value { return a.element.value < b.element.value }
            if a.element.w != b.element.w { return a.element.w > b.element.w }
            return a.offset < b.offset
        }.map(\.element)
        guard let last = sorted.last else { return .nan }
        let half = sorted.reduce(0.0) { $0 + $1.w } / 2
        var acc = 0.0
        for p in sorted {
            acc += p.w
            if acc >= half { return p.value }
        }
        return last.value
    }

    /// Marginal weighted median of the cloud: the robust centre, one axis at a time.
    private static func weightedCentre(_ list: [Source]) -> (lat: Double, lon: Double) {
        let lat = weightedMedian(list.map { (value: $0.latitude, w: weight($0.accuracyM)) })
        let lon = weightedMedian(list.map { (value: $0.longitude, w: weight($0.accuracyM)) })
        return (lat, lon)
    }

    /// The centre sits on (or next to) one of the inputs: its accuracy is the centre's own uncertainty.
    private static func centreAccuracyM(_ list: [Source], centre: (lat: Double, lon: Double)) -> Double {
        var best: Source?
        var bestD = Double.infinity
        for v in list {
            let d = RadarDirectionMath.haversineDistanceMeters(
                lat1: centre.lat, lon1: centre.lon, lat2: v.latitude, lon2: v.longitude
            )
            if d < bestD || (d == bestD && best != nil && v.accuracyM < (best?.accuracyM ?? .infinity)) {
                best = v
                bestD = d
            }
        }
        return best?.accuracyM ?? 0
    }

    private static func isOutlier(_ v: Source, centre: (lat: Double, lon: Double),
                                  accCentreM: Double, k: Double) -> Bool {
        let d = RadarDirectionMath.haversineDistanceMeters(
            lat1: centre.lat, lon1: centre.lon, lat2: v.latitude, lon2: v.longitude
        )
        return d > k * (v.accuracyM * v.accuracyM + accCentreM * accCentreM).squareRoot()
    }

    /// More precise wins; ties break on the method name (`ble` < `net` < `rssi`) so every port agrees.
    private static func mostPreciseIndex(_ list: [Source]) -> Int {
        var best = 0
        for i in list.indices {
            let a = list[i], b = list[best]
            if a.accuracyM < b.accuracyM { best = i }
            else if a.accuracyM == b.accuracyM, a.source < b.source { best = i }
        }
        return best
    }

    /// Weighted mean of the kept methods (w = 1/acc²), accuracy floored at the best single method's.
    private static func combine(_ used: [Source], rejected: [String], conflict: Bool) -> Fused {
        var sumW = 0.0, sumLat = 0.0, sumLon = 0.0
        for u in used {
            let w = weight(u.accuracyM)
            sumW += w
            sumLat += u.latitude * w
            sumLon += u.longitude * w
        }
        let combined = 1 / sumW.squareRoot()
        let floor = used.map(\.accuracyM).min() ?? 0
        return Fused(latitude: sumLat / sumW, longitude: sumLon / sumW,
                     accuracyM: max(combined, floor),
                     used: used.map(\.source), rejected: rejected, conflict: conflict)
    }
}
