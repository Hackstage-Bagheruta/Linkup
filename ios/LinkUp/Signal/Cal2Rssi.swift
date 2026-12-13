import Foundation

// MARK: - CAL-2 calibrated RSSI pipeline (Swift port of core/signal/cal2_rssi.mjs)

/// CAL-2 constants, identical to `CAL2_CONSTANTS` in `core/signal/cal2_rssi.mjs`.
/// Radio constants marked UNCALIBRATED are filled in by CAL-4 (docs/CALIBRATION_PLAN.md).
public enum Cal2Constants {
    /// Process noise Q in dB² per second (always scaled by dtSec).
    public static let processNoiseQPerSec: Double = 0.8
    /// Measurement noise R in dB² (σ = 5 dB).
    public static let measurementNoiseR: Double = 25.0
    public static let minDtSec: Double = 0.05
    /// Rolling 2 s upper-quantile (p75) prefilter against body / pocket dips.
    public static let prefilterWindowSec: Double = 2.0
    public static let veryCloseEnterDbm: Double = -62.0
    public static let nearbyEnterDbm: Double = -78.0
    public static let hysteresisDb: Double = 3.0
    /// No advert for this long → OUT_OF_RANGE.
    public static let timeoutSec: Double = 30.0
    /// UNCALIBRATED reference RSSI at 1 m per transmitter platform.
    public static let txPowerAndroidDbm: Double = -56.0
    public static let txPowerIosDbm: Double = -60.0
    /// UNCALIBRATED receiver offset (added to raw RSSI); 0 until CAL-4.
    public static let rxOffsetAndroidDbm: Double = 0.0
    public static let rxOffsetIosDbm: Double = 0.0
    /// Short-range exponent (d <= breakpointDistanceM).
    public static let pathLossShortN: Double = 2.0
    /// UNCALIBRATED crowd far-band exponent (continuous two-slope above breakpointDistanceM).
    public static let pathLossCrowdN: Double = 2.7
    /// Breakpoint distance (m) where the continuous two-slope model switches from pathLossShortN to pathLossCrowdN.
    public static let breakpointDistanceM: Double = 1.0
    public static let minValidRssiDbm: Double = -127.0
    public static let maxValidRssiDbm: Double = 20.0
}

public enum Cal2Rssi {
    /// Nearest-rank p75 of ascending samples: index floor((3n − 1) / 4).
    public static func p75OfSorted(_ sortedAsc: [Double]) -> Double? {
        guard !sortedAsc.isEmpty else { return nil }
        return sortedAsc[(3 * sortedAsc.count - 1) / 4]
    }

    /// Band with 3 dB exit hysteresis: IMMEDIATE ≥ −62 (exit < −65), NEAR ≥ −78 (exit < −81), else FAR.
    public static func classify(_ filteredRssiDbm: Double, current: ProximityBucket) -> ProximityBucket {
        let vcEnter = Cal2Constants.veryCloseEnterDbm
        let vcExit = vcEnter - Cal2Constants.hysteresisDb
        let nearEnter = Cal2Constants.nearbyEnterDbm
        let nearExit = nearEnter - Cal2Constants.hysteresisDb

        switch current {
        case .immediate:
            if filteredRssiDbm >= vcExit { return .immediate }
            return filteredRssiDbm >= nearExit ? .near : .far
        case .near:
            if filteredRssiDbm >= vcEnter { return .immediate }
            if filteredRssiDbm >= nearExit { return .near }
            return .far
        case .far, .outOfRange:
            if filteredRssiDbm >= vcEnter { return .immediate }
            if filteredRssiDbm >= nearEnter { return .near }
            return .far
        }
    }

    /// Release wording (docs/design/terminology.md).
    public static func bandWord(_ band: ProximityBucket) -> String {
        switch band {
        case .immediate: return "Very close"
        case .near: return "Nearby"
        case .far: return "Far"
        case .outOfRange: return "Not nearby"
        }
    }

    /// Meters are shown only inside Very close, rounded to 0.5 m: "Very close · About 1 m".
    public static func displayText(_ band: ProximityBucket, distanceM: Double) -> String {
        let word = bandWord(band)
        guard band == .immediate else { return word }
        let rounded = max(0.5, (distanceM * 2).rounded(.toNearestOrAwayFromZero) / 2)
        let number = rounded == rounded.rounded(.down)
            ? String(Int(rounded))
            : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        return "\(word) · About \(number) m"
    }

    /// RADAR-CAL-1 (91bddc30 Part A): per-platform reference TX power at 1 m.
    /// Uses `txPowerIosDbm` (−60 dBm) when `peerPlatform` is `"ios"`, else `txPowerAndroidDbm` (−56 dBm).
    public static func txPowerForPlatform(_ peerPlatform: String?) -> Double {
        if let p = peerPlatform?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), p == "ios" {
            return Cal2Constants.txPowerIosDbm
        }
        return Cal2Constants.txPowerAndroidDbm
    }

    /// Log-distance model with the same clamps as `rssiToDistanceMeters` (0.1–100 m).
    public static func distanceMeters(rssi: Double, txPowerDbm: Double, pathLossExponent: Double) -> Double {
        let raw = pow(10.0, (txPowerDbm - rssi) / (10.0 * pathLossExponent))
        return min(100.0, max(0.1, raw))
    }

    /// RADAR-CAL-1 (91bddc30 Part A): continuous, strictly monotonic two-slope log-distance estimator.
    /// - For d <= breakpointDistanceM (2.0 m): `d = 10^((tx - rssi) / (10 * nShort))`
    /// - For d >  breakpointDistanceM (2.0 m): `d = d_bp * 10^((tx - delta_bp - rssi) / (10 * nCrowd))`
    ///   where `delta_bp = 10 * nShort * log10(d_bp)`.
    public static func cal2DistanceMeters(
        filteredRssiDbm: Double,
        txPowerDbm: Double = Cal2Constants.txPowerAndroidDbm
    ) -> Double {
        let nShort = Cal2Constants.pathLossShortN
        let nCrowd = Cal2Constants.pathLossCrowdN
        let dBp = Cal2Constants.breakpointDistanceM
        let deltaBp = 10.0 * nShort * log10(dBp)
        let rssiAtBp = txPowerDbm - deltaBp
        if filteredRssiDbm >= rssiAtBp {
            return distanceMeters(rssi: filteredRssiDbm, txPowerDbm: txPowerDbm, pathLossExponent: nShort)
        }
        return dBp * pow(10.0, (rssiAtBp - filteredRssiDbm) / (10.0 * nCrowd))
    }
}

public struct Cal2Reading: Equatable, Sendable {
    public let prefilteredRssiDbm: Double
    public let filteredRssiDbm: Double
    public let band: ProximityBucket
    public let displayText: String
    public let distanceM: Double
}

/// Per-peer pipeline: rx offset → 2 s p75 prefilter → dtSec Kalman (Q = 0.8/s, R = 25) → band with
/// hysteresis + 30 s timeout. Mirrors `Cal2RssiTracker` in cal2_rssi.mjs step by step.
public struct Cal2RssiTracker: Equatable, Sendable {
    public let txPowerDbm: Double
    public let rxOffsetDbm: Double

    private var samples: [(t: Double, rssi: Double)] = []
    private var x: Double?
    private var p: Double?
    private var sampleCount = 0
    public private(set) var lastSeenSec: Double?
    public private(set) var currentBand: ProximityBucket = .outOfRange
    public private(set) var lastFilteredRssi: Double?

    public init(
        txPowerDbm: Double? = nil,
        peerPlatform: String? = nil,
        rxOffsetDbm: Double = Cal2Constants.rxOffsetAndroidDbm
    ) {
        self.txPowerDbm = txPowerDbm ?? Cal2Rssi.txPowerForPlatform(peerPlatform)
        self.rxOffsetDbm = rxOffsetDbm
    }

    public static func == (lhs: Cal2RssiTracker, rhs: Cal2RssiTracker) -> Bool {
        lhs.txPowerDbm == rhs.txPowerDbm && lhs.rxOffsetDbm == rhs.rxOffsetDbm
            && lhs.samples.map(\.t) == rhs.samples.map(\.t) && lhs.samples.map(\.rssi) == rhs.samples.map(\.rssi)
            && lhs.x == rhs.x && lhs.p == rhs.p && lhs.sampleCount == rhs.sampleCount
            && lhs.lastSeenSec == rhs.lastSeenSec && lhs.currentBand == rhs.currentBand
    }

    private mutating func resetFilters() {
        samples.removeAll()
        x = nil
        p = nil
        sampleCount = 0
    }

    /// Continuous two-slope distance estimate (monotonic across the breakpoint, independent of band hysteresis).
    public var distanceM: Double {
        guard let filtered = lastFilteredRssi else { return 100.0 }
        return Cal2Rssi.cal2DistanceMeters(filteredRssiDbm: filtered, txPowerDbm: txPowerDbm)
    }

    /// Processes one raw advert RSSI at `tSec` (seconds).
    @discardableResult
    public mutating func update(rawRssiDbm: Double, at tSec: Double) -> Cal2Reading {
        let clamped = max(Cal2Constants.minValidRssiDbm, min(Cal2Constants.maxValidRssiDbm, rawRssiDbm + rxOffsetDbm))
        if let last = lastSeenSec, tSec - last > Cal2Constants.timeoutSec {
            resetFilters()
            currentBand = .outOfRange
        }

        // 2 s p75 prefilter
        let cutoff = tSec - Cal2Constants.prefilterWindowSec
        samples = samples.filter { $0.t >= cutoff && $0.t <= tSec }
        samples.append((t: tSec, rssi: clamped))
        let prefiltered = Cal2Rssi.p75OfSorted(samples.map(\.rssi).sorted()) ?? clamped

        // dtSec Kalman
        let dtSec: Double?
        if let last = lastSeenSec, tSec > last {
            dtSec = max(Cal2Constants.minDtSec, tSec - last)
        } else {
            dtSec = sampleCount > 0 ? Cal2Constants.minDtSec : nil
        }
        if let xPrev = x, let pPrev = p {
            let qEff = dtSec.map { Cal2Constants.processNoiseQPerSec * $0 } ?? Cal2Constants.processNoiseQPerSec
            let pPred = pPrev + qEff
            let s = pPred + Cal2Constants.measurementNoiseR
            let k = pPred / s
            x = xPrev + k * (prefiltered - xPrev)
            p = (1.0 - k) * pPred
        } else {
            x = prefiltered
            p = Cal2Constants.measurementNoiseR
        }
        sampleCount += 1

        let filtered = x ?? prefiltered
        lastSeenSec = tSec
        lastFilteredRssi = filtered
        currentBand = Cal2Rssi.classify(filtered, current: currentBand)
        let distance = distanceM
        return Cal2Reading(
            prefilteredRssiDbm: prefiltered,
            filteredRssiDbm: filtered,
            band: currentBand,
            displayText: Cal2Rssi.displayText(currentBand, distanceM: distance),
            distanceM: distance
        )
    }

    /// Band at `nowSec`, applying the 30 s staleness timeout.
    public mutating func bandAt(_ nowSec: Double) -> ProximityBucket {
        guard let last = lastSeenSec else { return .outOfRange }
        if nowSec - last > Cal2Constants.timeoutSec {
            currentBand = .outOfRange
        }
        return currentBand
    }
}

// MARK: - Release wording (task 30f6662a + CAL-2)

extension ReleaseWording {
    /// Proximity word from the CAL-2 RSSI band: "Very close" / "Nearby" / "Far" / "Not nearby".
    static func proximity(band: ProximityBucket) -> String {
        Cal2Rssi.bandWord(band)
    }

    /// Full radar text: meters (as "About X m") only inside Very close, e.g. "Very close · About 1 m".
    static func proximityText(band: ProximityBucket, distanceM: Double) -> String {
        Cal2Rssi.displayText(band, distanceM: distanceM)
    }
}
