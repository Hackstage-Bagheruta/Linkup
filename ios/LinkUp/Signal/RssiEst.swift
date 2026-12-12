import Foundation

/// LOC-RSSI-EST (task 59fd3132): Method C of the redundant location system — finder-side estimation from
/// BLE RSSI only, zero data sent to third parties. Pure port of `core/radar/rssi_est.mjs`; replays
/// `core/radar/traces/rssi_est_vectors.json` in `RssiEstVectorTests`.
///
/// 1. Walk-aperture (`estimateFromWalk`): the finder's BLE RSSI samples plus the finder's own GPS track give
///    a quasi-static friend's `{ lat, lon, accM }` via a deterministic 2D Huber-weighted Bayesian grid
///    posterior. Feeds LOC-FUSE as source C (`rssi`).
/// 2. Body-turn (`estimateBearingFromTurn`): the finder turns ~360° with the phone against the chest; body
///    attenuation produces a cardioid whose peak yields `{ bearingDeg, spreadDeg }` — a bearing cone, never a
///    lat/lon, so it never enters the fusion and stays a Find-mode hint.
public enum RssiEst {
    /// Frozen Earth radius matching RADAR-3 / RADAR-6.
    public static let earthRadiusM: Double = 6_371_000
    /// Default reference RSSI at 1.0 m (dBm); midpoint of Android (-56) and iOS (-60).
    public static let txPowerDbm: Double = -59.0
    /// Default outdoor / festival log-distance path-loss exponent.
    public static let pathLossN: Double = 2.4
    /// Expected RSSI measurement noise std-dev (dB) for likelihood weighting.
    public static let rssiSigmaDb: Double = 4.5
    /// Huber transition threshold in multiples of sigma (down-weights body-shadow dips).
    public static let huberK: Double = 1.8
    /// Minimum paired RSSI samples required for walk-aperture estimation.
    public static let minWalkSamples: Double = 6
    /// Minimum finder track aperture (max pairwise distance in m) to avoid stationary collapse.
    public static let minTrackApertureM: Double = 8.0
    /// Maximum time gap (s) when matching an RSSI sample to the finder's own GPS track.
    public static let maxSampleTrackGapSec: Double = 5.0
    /// Maximum age window (s) of walk samples relative to the newest paired sample.
    public static let maxWalkWindowSec: Double = 60.0
    /// Minimum and maximum reported walk-aperture accuracy (m).
    public static let minAccM: Double = 5.0
    public static let maxAccM: Double = 25.0
    /// Reject the estimate as too ambiguous if the raw posterior uncertainty exceeds this (m).
    public static let maxAmbiguousAccM: Double = 32.0
    /// Default assumed finder GPS accuracy (m) when a track point omits `accM`.
    public static let defaultOwnAccM: Double = 4.0
    /// Coarse and fine 2D grid step sizes (m).
    public static let coarseStepM: Double = 2.0
    public static let fineStepM: Double = 0.5
    /// Minimum valid RSSI samples required for body-turn bearing estimation.
    public static let minTurnSamples: Double = 8
    /// Number of equal heading sectors (12 × 30° = 360°).
    public static let turnSectorCount: Double = 12
    /// Minimum heading coverage (deg) required for a valid body-turn (8 of 12 sectors).
    public static let minTurnCoverageDeg: Double = 240
    /// Minimum peak-to-trough sector RSSI contrast (dB) to accept a body-turn bearing.
    public static let minTurnContrastDb: Double = 4.0
    /// Realistic body-turn bearing cone half-width bounds (deg).
    public static let minSpreadDeg: Double = 30.0
    public static let maxSpreadDeg: Double = 60.0
    /// Valid RSSI bounds (dBm).
    public static let minValidRssiDbm: Double = -127.0
    public static let maxValidRssiDbm: Double = 20.0

    // MARK: - Inputs / outputs

    /// One finder-side RSSI observation. The reference accepts `t` / `at` / `tSec` and `rssi` / `rssiDbm`;
    /// the first finite one wins, so a clock or a caller can use whichever it has.
    public struct Sample: Equatable, Sendable {
        public var t: Double?
        public var at: Double?
        public var tSec: Double?
        public var rssi: Double?
        public var rssiDbm: Double?

        public init(t: Double? = nil, at: Double? = nil, tSec: Double? = nil,
                    rssi: Double? = nil, rssiDbm: Double? = nil) {
            self.t = t
            self.at = at
            self.tSec = tSec
            self.rssi = rssi
            self.rssiDbm = rssiDbm
        }

        /// `Number.isFinite(s.t) ? s.t : Number.isFinite(s.at) ? s.at : …` (a NaN field falls through).
        public var resolvedTime: Double? {
            if let t, t.isFinite { return t }
            if let at, at.isFinite { return at }
            if let tSec, tSec.isFinite { return tSec }
            return nil
        }

        public var resolvedRssi: Double? {
            if let rssi, rssi.isFinite { return rssi }
            if let rssiDbm, rssiDbm.isFinite { return rssiDbm }
            return nil
        }
    }

    /// One point of the finder's own GPS track.
    public struct TrackPoint: Equatable, Sendable {
        public var t: Double?
        public var at: Double?
        public var tSec: Double?
        public var latitude: Double
        public var longitude: Double
        /// Finder accuracy; omitted / non-positive falls back to `defaultOwnAccM`.
        public var accuracyM: Double?

        public init(latitude: Double, longitude: Double, t: Double? = nil, at: Double? = nil,
                    tSec: Double? = nil, accuracyM: Double? = nil) {
            self.latitude = latitude
            self.longitude = longitude
            self.t = t
            self.at = at
            self.tSec = tSec
            self.accuracyM = accuracyM
        }

        public var resolvedTime: Double? {
            if let t, t.isFinite { return t }
            if let at, at.isFinite { return at }
            if let tSec, tSec.isFinite { return tSec }
            return nil
        }
    }

    /// One body-turn observation: the compass heading the finder held while sampling the friend's RSSI.
    public struct HeadingSample: Equatable, Sendable {
        public var headingDeg: Double
        public var rssi: Double?
        public var rssiDbm: Double?

        public init(headingDeg: Double, rssi: Double? = nil, rssiDbm: Double? = nil) {
            self.headingDeg = headingDeg
            self.rssi = rssi
            self.rssiDbm = rssiDbm
        }

        public var resolvedRssi: Double? {
            if let rssi, rssi.isFinite { return rssi }
            if let rssiDbm, rssiDbm.isFinite { return rssiDbm }
            return nil
        }
    }

    /// Walk-aperture estimate (Method C1): a position with an honest accuracy.
    public struct WalkEstimate: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyM: Double
        public var samplesUsed: Int
        public var apertureM: Double

        public init(latitude: Double, longitude: Double, accuracyM: Double, samplesUsed: Int, apertureM: Double) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyM = accuracyM
            self.samplesUsed = samplesUsed
            self.apertureM = apertureM
        }
    }

    /// Body-turn bearing (Method C2): a cone, never a position.
    public struct TurnBearing: Equatable, Sendable {
        public var bearingDeg: Double
        public var spreadDeg: Double
        public var samplesUsed: Int
        public var coverageDeg: Double
        public var contrastDb: Double

        public init(bearingDeg: Double, spreadDeg: Double, samplesUsed: Int, coverageDeg: Double, contrastDb: Double) {
            self.bearingDeg = bearingDeg
            self.spreadDeg = spreadDeg
            self.samplesUsed = samplesUsed
            self.coverageDeg = coverageDeg
            self.contrastDb = contrastDb
        }
    }

    /// Tuning overrides for `estimateFromWalk`; a nil / non-finite value keeps the contract default.
    public struct WalkOptions: Equatable, Sendable {
        public var txPowerDbm: Double?
        public var pathLossN: Double?
        public var rssiSigmaDb: Double?
        public var huberK: Double?
        public var minWalkSamples: Double?
        public var minTrackApertureM: Double?
        public var maxSampleTrackGapSec: Double?
        public var maxWalkWindowSec: Double?

        public init(txPowerDbm: Double? = nil, pathLossN: Double? = nil, rssiSigmaDb: Double? = nil,
                    huberK: Double? = nil, minWalkSamples: Double? = nil, minTrackApertureM: Double? = nil,
                    maxSampleTrackGapSec: Double? = nil, maxWalkWindowSec: Double? = nil) {
            self.txPowerDbm = txPowerDbm
            self.pathLossN = pathLossN
            self.rssiSigmaDb = rssiSigmaDb
            self.huberK = huberK
            self.minWalkSamples = minWalkSamples
            self.minTrackApertureM = minTrackApertureM
            self.maxSampleTrackGapSec = maxSampleTrackGapSec
            self.maxWalkWindowSec = maxWalkWindowSec
        }
    }

    /// Tuning overrides for `estimateBearingFromTurn`; a nil / non-finite value keeps the contract default.
    public struct TurnOptions: Equatable, Sendable {
        public var minTurnSamples: Double?
        public var turnSectorCount: Double?
        public var minTurnCoverageDeg: Double?
        public var minTurnContrastDb: Double?

        public init(minTurnSamples: Double? = nil, turnSectorCount: Double? = nil,
                    minTurnCoverageDeg: Double? = nil, minTurnContrastDb: Double? = nil) {
            self.minTurnSamples = minTurnSamples
            self.turnSectorCount = turnSectorCount
            self.minTurnCoverageDeg = minTurnCoverageDeg
            self.minTurnContrastDb = minTurnContrastDb
        }
    }

    // MARK: - Path loss

    /// Expected BLE RSSI (dBm) at distance `dMeters` under the log-distance path-loss model.
    public static func expectedRssiDbm(_ dMeters: Double, txPowerDbm: Double = RssiEst.txPowerDbm,
                                       pathLossN: Double = RssiEst.pathLossN) -> Double {
        let d = max(1.0, dMeters)
        return txPowerDbm - 10.0 * pathLossN * log10(d)
    }

    // MARK: - Method C1: walk aperture

    /// Walk-aperture RSSI localization: the finder's RSSI samples + own GPS track → a friend position.
    public static func estimateFromWalk(_ samples: [Sample], ownTrack: [TrackPoint],
                                        options: WalkOptions = WalkOptions()) -> WalkEstimate? {
        let txPowerDbm = finiteOr(options.txPowerDbm, Self.txPowerDbm)
        let pathLossN = positiveOr(options.pathLossN, Self.pathLossN)
        let sigmaDb = positiveOr(options.rssiSigmaDb, Self.rssiSigmaDb)
        let huberK = positiveOr(options.huberK, Self.huberK)
        let minSamples = finiteOr(options.minWalkSamples, Self.minWalkSamples)
        let minApertureM = finiteOr(options.minTrackApertureM, Self.minTrackApertureM)
        let maxGapSec = finiteOr(options.maxSampleTrackGapSec, Self.maxSampleTrackGapSec)
        let maxWindowSec = finiteOr(options.maxWalkWindowSec, Self.maxWalkWindowSec)

        var cleanTrack: [Track] = []
        for p in ownTrack {
            guard let t = p.resolvedTime, isValidCoord(p.latitude, p.longitude) else { continue }
            let accM = (p.accuracyM?.isFinite == true && (p.accuracyM ?? 0) > 0)
                ? (p.accuracyM ?? Self.defaultOwnAccM) : Self.defaultOwnAccM
            cleanTrack.append(Track(t: t, lat: p.latitude, lon: p.longitude, accM: accM))
        }
        guard cleanTrack.count >= 2 else { return nil }
        cleanTrack = stableSortedByTime(cleanTrack)

        var cleanSamples: [(t: Double, rssi: Double)] = []
        for s in samples {
            guard let t = s.resolvedTime, isValidRssi(s.resolvedRssi ?? .nan) else { continue }
            cleanSamples.append((t: t, rssi: s.resolvedRssi ?? .nan))
        }
        guard Double(cleanSamples.count) >= minSamples else { return nil }
        cleanSamples = cleanSamples.enumerated().sorted { a, b in
            a.element.t != b.element.t ? a.element.t < b.element.t : a.offset < b.offset
        }.map(\.element)

        var pairedAll: [Paired] = []
        for s in cleanSamples {
            guard let pos = interpolateTrack(cleanTrack, t: s.t, maxGapSec: maxGapSec) else { continue }
            pairedAll.append(Paired(t: s.t, rssi: s.rssi, lat: pos.lat, lon: pos.lon, accM: pos.accM))
        }
        guard Double(pairedAll.count) >= minSamples else { return nil }

        guard let tNewest = pairedAll.last?.t else { return nil }
        let paired = pairedAll.filter { tNewest - $0.t <= maxWindowSec }
        guard Double(paired.count) >= minSamples else { return nil }

        // Origin at mean finder position.
        var lat0 = 0.0, lon0 = 0.0
        for p in paired {
            lat0 += p.lat
            lon0 += p.lon
        }
        lat0 /= Double(paired.count)
        lon0 /= Double(paired.count)

        let pts: [Point] = paired.map { p in
            let xy = toLocalXY(p.lat, p.lon, lat0: lat0, lon0: lon0)
            return Point(x: xy.x, y: xy.y, rssi: p.rssi, accM: p.accM)
        }

        // Measure track aperture (maximum pairwise separation along the paired track).
        var apertureM = 0.0
        for i in pts.indices {
            for j in (i + 1)..<pts.count {
                let d = hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y)
                if d > apertureM { apertureM = d }
            }
        }
        guard apertureM >= minApertureM else { return nil }

        // Center search grid near the strongest-RSSI observations (friend is nearest there).
        let maxRssi = pts.map(\.rssi).max() ?? 0
        var anchorX = 0.0, anchorY = 0.0, anchorW = 0.0
        for p in pts {
            let w = exp((p.rssi - maxRssi) / 4.0)
            anchorX += w * p.x
            anchorY += w * p.y
            anchorW += w
        }
        anchorX /= anchorW
        anchorY /= anchorW

        // Rough maximum plausible range from the strongest RSSI, to size the grid cleanly.
        let estNearestD = pow(10, max(0, (txPowerDbm - maxRssi) / (10 * pathLossN)))
        let halfSpan = clamp(max(30, max(estNearestD * 1.8 + 15, apertureM * 0.8 + 15)), 30, 80)

        // Coarse 2 m grid across the full neighborhood → captures bimodal / ambiguous uncertainty honestly.
        let coarse = evalGrid(cx: anchorX, cy: anchorY, half: halfSpan, step: Self.coarseStepM, pts: pts,
                              txPowerDbm: txPowerDbm, pathLossN: pathLossN, sigmaDb: sigmaDb, huberK: huberK)
        // Fine 0.5 m refinement around the coarse MAP cell for sub-meter centroid precision.
        let fine = evalGrid(cx: coarse.bestX, cy: coarse.bestY, half: 4.0, step: Self.fineStepM, pts: pts,
                            txPowerDbm: txPowerDbm, pathLossN: pathLossN, sigmaDb: sigmaDb, huberK: huberK)

        let ownAccMedian = median(pts.map(\.accM))
        // Coarse global posterior spread (mirror ambiguity) in quadrature with finder GPS accuracy;
        // the 1.25 factor calibrates the 2D RMS radius to ~85% containment.
        let rawAccM = hypot(coarse.rmsM * 1.25, ownAccMedian)
        guard rawAccM <= Self.maxAmbiguousAccM else { return nil }

        let accuracyM = clamp(rawAccM, Self.minAccM, Self.maxAccM)
        // Fine centroid when the posterior is unimodal; otherwise the coarse posterior mean.
        let useFine = hypot(fine.mx - coarse.mx, fine.my - coarse.my) <= max(6.0, coarse.rmsM)
        let fx = useFine ? fine.mx : coarse.mx
        let fy = useFine ? fine.my : coarse.my
        let out = fromLocalXY(fx, fy, lat0: lat0, lon0: lon0)
        return WalkEstimate(latitude: out.lat, longitude: out.lon, accuracyM: accuracyM,
                            samplesUsed: paired.count, apertureM: apertureM)
    }

    // MARK: - Method C2: body turn

    /// Body-turn RSSI bearing: sector-binned cardioid fit → `{ bearingDeg, spreadDeg }`, or `nil` when the
    /// coverage or the signal contrast is insufficient. Emits a cone, never lat/lon.
    public static func estimateBearingFromTurn(_ samples: [HeadingSample],
                                               options: TurnOptions = TurnOptions()) -> TurnBearing? {
        let minSamples = finiteOr(options.minTurnSamples, Self.minTurnSamples)
        let sectorCountDouble = finiteOr(options.turnSectorCount, Self.turnSectorCount)
        let minCoverageDeg = finiteOr(options.minTurnCoverageDeg, Self.minTurnCoverageDeg)
        let minContrastDb = finiteOr(options.minTurnContrastDb, Self.minTurnContrastDb)
        let sectorCount = max(1, Int(sectorCountDouble))

        var clean: [(headingDeg: Double, rssi: Double)] = []
        for s in samples {
            let h = s.headingDeg
            let r = s.resolvedRssi ?? .nan
            guard h.isFinite, isValidRssi(r) else { continue }
            clean.append((headingDeg: RadarDirectionMath.normalizeDegrees(h), rssi: r))
        }
        guard Double(clean.count) >= minSamples else { return nil }

        // Equal angular sectors, per-sector median RSSI (removes uneven-speed bias and single spikes).
        let sectorWidth = 360.0 / Double(sectorCount)
        var buckets = [[Double]](repeating: [], count: sectorCount)
        for s in clean {
            let idx = min(sectorCount - 1, Int((s.headingDeg / sectorWidth).rounded(.down)))
            buckets[idx].append(s.rssi)
        }

        var sectors: [(rad: Double, rssi: Double)] = []
        for i in 0..<sectorCount where !buckets[i].isEmpty {
            let centerDeg = (Double(i) + 0.5) * sectorWidth
            sectors.append((rad: centerDeg * degToRad, rssi: median(buckets[i])))
        }

        let coverageDeg = Double(sectors.count) * sectorWidth
        guard coverageDeg >= minCoverageDeg, sectors.count >= 4 else { return nil }

        let minR = sectors.map(\.rssi).min() ?? .infinity
        let maxR = sectors.map(\.rssi).max() ?? -.infinity
        let contrastDb = maxR - minR
        guard contrastDb >= minContrastDb else { return nil }

        // Exact 3×3 normal equations for r_k ≈ a0 + c·cos(θ_k) + s·sin(θ_k).
        let m = Double(sectors.count)
        var sumC = 0.0, sumS = 0.0, sumCC = 0.0, sumSS = 0.0, sumCS = 0.0
        var sumR = 0.0, sumRC = 0.0, sumRS = 0.0
        for sec in sectors {
            let c = cos(sec.rad)
            let s = sin(sec.rad)
            sumC += c
            sumS += s
            sumCC += c * c
            sumSS += s * s
            sumCS += c * s
            sumR += sec.rssi
            sumRC += sec.rssi * c
            sumRS += sec.rssi * s
        }
        let matrix: [[Double]] = [
            [m, sumC, sumS],
            [sumC, sumCC, sumCS],
            [sumS, sumCS, sumSS],
        ]
        guard let sol = solve3x3(matrix, [sumR, sumRC, sumRS]) else { return nil }
        let a0 = sol[0], cCoef = sol[1], sCoef = sol[2]
        let amp = hypot(cCoef, sCoef)
        guard amp.isFinite, amp >= minContrastDb * 0.25 else { return nil }

        let bearingDeg = RadarDirectionMath.normalizeDegrees(atan2(sCoef, cCoef) * radToDeg)

        // Residual RMS of the cardioid fit → maps SNR monotonically into the [30°, 60°] cone half-width.
        var sqErr = 0.0
        for sec in sectors {
            let pred = a0 + cCoef * cos(sec.rad) + sCoef * sin(sec.rad)
            let err = sec.rssi - pred
            sqErr += err * err
        }
        let resRms = (sqErr / m).squareRoot()
        let snr = amp / max(1.0, resRms)
        let spreadDeg = clamp(
            Self.minSpreadDeg + (Self.maxSpreadDeg - Self.minSpreadDeg) / (1.0 + max(0, snr - 0.5)),
            Self.minSpreadDeg, Self.maxSpreadDeg
        )
        return TurnBearing(bearingDeg: bearingDeg, spreadDeg: spreadDeg, samplesUsed: clean.count,
                           coverageDeg: coverageDeg, contrastDb: contrastDb)
    }

    /// Walk-aperture estimate as a LOC-FUSE source C entry (`source: 'rssi'`), or `nil`.
    public static func toFuseSource(_ estimate: WalkEstimate?, at atSec: Double) -> LocFuse.Source? {
        guard let estimate else { return nil }
        return LocFuse.Source(source: LocFuse.Method.rssi, latitude: estimate.latitude,
                              longitude: estimate.longitude, accuracyM: estimate.accuracyM, at: atSec)
    }

    // MARK: - Internals (one-to-one with rssi_est.mjs)

    private static let degToRad = Double.pi / 180
    private static let radToDeg = 180 / Double.pi

    private struct Track {
        var t: Double
        var lat: Double
        var lon: Double
        var accM: Double
    }

    private struct Paired {
        var t: Double
        var rssi: Double
        var lat: Double
        var lon: Double
        var accM: Double
    }

    private struct Point {
        var x: Double
        var y: Double
        var rssi: Double
        var accM: Double
    }

    private struct GridEval {
        var mx: Double
        var my: Double
        var bestX: Double
        var bestY: Double
        var rmsM: Double
    }

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { max(lo, min(hi, v)) }

    private static func finiteOr(_ v: Double?, _ fallback: Double) -> Double {
        guard let v, v.isFinite else { return fallback }
        return v
    }

    private static func positiveOr(_ v: Double?, _ fallback: Double) -> Double {
        guard let v, v.isFinite, v > 0 else { return fallback }
        return v
    }

    private static func isValidRssi(_ r: Double) -> Bool {
        r.isFinite && r >= minValidRssiDbm && r <= maxValidRssiDbm
    }

    private static func isValidCoord(_ lat: Double, _ lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180
    }

    private static func stableSortedByTime(_ track: [Track]) -> [Track] {
        track.enumerated().sorted { a, b in
            a.element.t != b.element.t ? a.element.t < b.element.t : a.offset < b.offset
        }.map(\.element)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let m = sorted.count >> 1
        return sorted.count % 2 == 1 ? sorted[m] : 0.5 * (sorted[m - 1] + sorted[m])
    }

    /// Local flat-Earth projection (East x, North y in meters) around `(lat0, lon0)`.
    private static func toLocalXY(_ lat: Double, _ lon: Double, lat0: Double, lon0: Double) -> (x: Double, y: Double) {
        let cosLat0 = cos(lat0 * degToRad)
        return ((lon - lon0) * degToRad * earthRadiusM * cosLat0, (lat - lat0) * degToRad * earthRadiusM)
    }

    private static func fromLocalXY(_ x: Double, _ y: Double, lat0: Double, lon0: Double) -> (lat: Double, lon: Double) {
        let cosLat0 = max(1e-6, cos(lat0 * degToRad))
        return (lat0 + (y / earthRadiusM) * radToDeg, lon0 + (x / (earthRadiusM * cosLat0)) * radToDeg)
    }

    /// Finder position interpolated from a time-sorted track, or `nil` when `t` is more than `maxGapSec`
    /// away from the nearest track point.
    private static func interpolateTrack(_ track: [Track], t: Double, maxGapSec: Double) -> Track? {
        let n = track.count
        guard n > 0 else { return nil }
        if t <= track[0].t { return track[0].t - t <= maxGapSec ? track[0] : nil }
        if t >= track[n - 1].t { return t - track[n - 1].t <= maxGapSec ? track[n - 1] : nil }
        var lo = 0
        var hi = n - 1
        while lo + 1 < hi {
            let mid = (lo + hi) >> 1
            if track[mid].t <= t { lo = mid } else { hi = mid }
        }
        let a = track[lo]
        let b = track[hi]
        let dt = b.t - a.t
        if dt <= 0 { return a }
        let gap = min(t - a.t, b.t - t)
        if gap > maxGapSec { return nil }
        let alpha = (t - a.t) / dt
        return Track(t: t,
                     lat: a.lat + alpha * (b.lat - a.lat),
                     lon: a.lon + alpha * (b.lon - a.lon),
                     accM: a.accM + alpha * (b.accM - a.accM))
    }

    /// Huber-robust negative log-likelihood for `r = measured - predicted` (dB): quadratic inside
    /// `k·sigma`, linear beyond, so occasional -15 dB body-shadow dips do not pull the estimate off-target.
    private static func huberLogLikelihood(_ residualDb: Double, sigmaDb: Double, k: Double) -> Double {
        let u = abs(residualDb) / sigmaDb
        if u <= k { return -0.5 * u * u }
        return -k * (u - 0.5 * k)
    }

    /// One 2D grid posterior: log-likelihood per cell, then the softmax-weighted centroid, the MAP cell and
    /// the RMS radius.
    private static func evalGrid(cx: Double, cy: Double, half: Double, step: Double, pts: [Point],
                                 txPowerDbm: Double, pathLossN: Double, sigmaDb: Double,
                                 huberK: Double) -> GridEval {
        let steps = Int(((2 * half) / step).rounded())
        var cellsX: [Double] = []
        var cellsY: [Double] = []
        var cellsLL: [Double] = []
        cellsX.reserveCapacity((steps + 1) * (steps + 1))
        cellsY.reserveCapacity((steps + 1) * (steps + 1))
        cellsLL.reserveCapacity((steps + 1) * (steps + 1))
        var maxLL = -Double.infinity
        for ix in 0...steps {
            let gx = cx - half + Double(ix) * step
            for iy in 0...steps {
                let gy = cy - half + Double(iy) * step
                var ll = 0.0
                for p in pts {
                    let d = hypot(gx - p.x, gy - p.y)
                    let pred = expectedRssiDbm(d, txPowerDbm: txPowerDbm, pathLossN: pathLossN)
                    ll += huberLogLikelihood(p.rssi - pred, sigmaDb: sigmaDb, k: huberK)
                }
                if ll > maxLL { maxLL = ll }
                cellsX.append(gx)
                cellsY.append(gy)
                cellsLL.append(ll)
            }
        }
        var sumW = 0.0
        var mx = 0.0
        var my = 0.0
        var bestX = cellsX.first ?? cx
        var bestY = cellsY.first ?? cy
        for i in cellsLL.indices {
            if cellsLL[i] == maxLL {
                bestX = cellsX[i]
                bestY = cellsY[i]
            }
            let w = exp(cellsLL[i] - maxLL)
            sumW += w
            mx += w * cellsX[i]
            my += w * cellsY[i]
        }
        mx /= sumW
        my /= sumW
        var varR = 0.0
        for i in cellsLL.indices {
            let w = exp(cellsLL[i] - maxLL)
            let dx = cellsX[i] - mx
            let dy = cellsY[i] - my
            varR += w * (dx * dx + dy * dy)
        }
        let rmsM = (varR / sumW).squareRoot()
        return GridEval(mx: mx, my: my, bestX: bestX, bestY: bestY, rmsM: rmsM)
    }

    /// Gauss-Jordan elimination with partial pivoting on a 3×4 augmented system (the reference's order).
    private static func solve3x3(_ mat: [[Double]], _ rhs: [Double]) -> [Double]? {
        guard mat.count == 3, rhs.count == 3, mat.allSatisfy({ $0.count == 3 }) else { return nil }
        var a = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 3)
        for i in 0..<3 {
            for j in 0..<3 { a[i][j] = mat[i][j] }
            a[i][3] = rhs[i]
        }
        for col in 0..<3 {
            var pivot = col
            for r in (col + 1)..<3 where abs(a[r][col]) > abs(a[pivot][col]) { pivot = r }
            if abs(a[pivot][col]) < 1e-10 { return nil }
            if pivot != col { a.swapAt(col, pivot) }
            let div = a[col][col]
            for k in col..<4 { a[col][k] /= div }
            for r in 0..<3 {
                if r == col { continue }
                let factor = a[r][col]
                for k in col..<4 { a[r][k] -= factor * a[col][k] }
            }
        }
        return [a[0][3], a[1][3], a[2][3]]
    }
}
