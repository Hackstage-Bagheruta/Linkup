import Foundation

// MARK: - Signal Errors

/// Validation and serialization errors matching `core/signal/` RangeError / TypeError checks.
public enum SignalError: Error, Equatable, Sendable {
    case invalidRSSI(Double)
    case invalidDtSec(Double)
    case invalidParameter(String)
    case invalidDeviceAddress
    case precisionMismatch(expected: Int, actual: Int)
    case invalidSerializedBuffer(String)
}

// MARK: - RSSI 1D Kalman Filter & Log-Distance Path Loss (`core/signal/kalman.mjs`)

/// Deterministic proximity bucket for the Friend Radar UI (`core/signal/kalman.mjs`).
public enum ProximityBucket: String, Codable, Equatable, Hashable, Sendable {
    /// `<= 2.0 m`
    case immediate = "IMMEDIATE"
    /// `2.0 m < d <= 10.0 m`
    case near = "NEAR"
    /// `10.0 m < d <= 30.0 m`
    case far = "FAR"
    /// `> 30.0 m`
    case outOfRange = "OUT_OF_RANGE"

    /// Maps a distance estimate in meters to a deterministic proximity bucket.
    public static func from(distanceMeters: Double) -> ProximityBucket {
        if distanceMeters <= 2.0 { return .immediate }
        if distanceMeters <= 10.0 { return .near }
        if distanceMeters <= 30.0 { return .far }
        return .outOfRange
    }
}

/// Result of a single RSSI Kalman filter update (`KalmanOutput` in `core/signal/kalman.mjs`).
public struct RSSIReading: Equatable, Sendable {
    /// Smoothed RSSI in dBm.
    public let smoothedRSSI: Double
    /// Clamped log-distance path-loss estimate in meters (`[minDistanceM, maxDistanceM]`).
    public let estimatedMeters: Double
    /// Deterministic proximity bucket derived from `estimatedMeters`.
    public let proximity: ProximityBucket
    /// Posterior error covariance `P_k` (dBm²).
    public let covariance: Double
    /// Kalman gain `K_k` applied on this update.
    public let kalmanGain: Double
    /// Total number of samples processed by the filter.
    public let sampleCount: Int

    /// Alias matching `core/signal/kalman.mjs` field name.
    public var filteredRssiDbm: Double { smoothedRSSI }
    /// Alias matching `core/signal/kalman.mjs` field name.
    public var distanceM: Double { estimatedMeters }

    public init(
        smoothedRSSI: Double,
        estimatedMeters: Double,
        proximity: ProximityBucket? = nil,
        covariance: Double = RSSIKalmanFilter.defaultMeasurementNoiseR,
        kalmanGain: Double = 1.0,
        sampleCount: Int = 1
    ) {
        self.smoothedRSSI = smoothedRSSI
        self.estimatedMeters = estimatedMeters
        self.proximity = proximity ?? ProximityBucket.from(distanceMeters: estimatedMeters)
        self.covariance = covariance
        self.kalmanGain = kalmanGain
        self.sampleCount = sampleCount
    }
}

/// Pure, deterministic 1D scalar Kalman filter for BLE RSSI smoothing and log-distance estimation.
///
/// Exact parity with `core/signal/kalman.mjs`:
/// - First sample: `x_0 = z_0`, `P_0 = R`, `K_0 = 1.0`.
/// - Subsequent sample: `qEff = dtSec != nil ? Q * dtSec : Q`, `P_pred = P + qEff`,
///   `K = P_pred / (P_pred + R)`, `x = x + K * (z - x)`, `P = (1 - K) * P_pred`.
/// - Distance: `clamp(10 ^ ((txPowerDbm - x) / (10 * n)), minDistanceM, maxDistanceM)`.
public struct RSSIKalmanFilter: Equatable, Sendable {
    public static let defaultProcessNoiseQ: Double = 0.125
    public static let defaultMeasurementNoiseR: Double = 4.0
    public static let defaultTxPowerDbm: Double = -59.0
    public static let defaultPathLossExponent: Double = 2.2
    public static let defaultMinDistanceM: Double = 0.1
    public static let defaultMaxDistanceM: Double = 100.0
    public static let defaultMinValidRssiDbm: Double = -127.0
    public static let defaultMaxValidRssiDbm: Double = 20.0

    /// Process noise variance `Q` (dBm² per step, or per second when `dtSec != nil`).
    public let processNoiseQ: Double
    /// Measurement noise variance `R` (dBm²).
    public let measurementNoiseR: Double
    /// Calibrated RSSI at 1.0 meter in dBm.
    public let txPowerDbm: Double
    /// Path-loss exponent `n`.
    public let pathLossExponent: Double
    /// Lower clamp on distance estimate in meters.
    public let minDistanceM: Double
    /// Upper clamp on distance estimate in meters.
    public let maxDistanceM: Double
    /// Minimum valid BLE RSSI in dBm.
    public let minValidRssiDbm: Double
    /// Maximum valid BLE RSSI in dBm.
    public let maxValidRssiDbm: Double

    /// Convenience aliases for existing callers.
    public var txPower: Double { txPowerDbm }
    public var processNoise: Double { processNoiseQ }
    public var measurementNoise: Double { measurementNoiseR }

    private var estimate: Double?
    private var errorCovariance: Double?

    /// Total number of valid samples processed.
    public private(set) var sampleCount: Int = 0
    /// Most recent Kalman gain `K_k`.
    public private(set) var kalmanGain: Double = 0.0

    /// Current smoothed RSSI in dBm, if at least one sample has been processed.
    public var currentRSSI: Double? { estimate }

    /// Current posterior error covariance `P`, if at least one sample has been processed.
    public var covariance: Double? { errorCovariance }

    /// Current clamped distance estimate in meters, if initialized.
    public var estimatedMeters: Double? {
        guard let rssi = estimate else { return nil }
        return Self.distanceMeters(
            rssi: rssi,
            txPowerDbm: txPowerDbm,
            pathLossExponent: pathLossExponent,
            minDistanceM: minDistanceM,
            maxDistanceM: maxDistanceM
        )
    }

    /// Current proximity bucket, if initialized.
    public var proximity: ProximityBucket? {
        estimatedMeters.map { ProximityBucket.from(distanceMeters: $0) }
    }

    public init(
        processNoiseQ: Double = defaultProcessNoiseQ,
        measurementNoiseR: Double = defaultMeasurementNoiseR,
        txPowerDbm: Double = defaultTxPowerDbm,
        pathLossExponent: Double = defaultPathLossExponent,
        minDistanceM: Double = defaultMinDistanceM,
        maxDistanceM: Double = defaultMaxDistanceM,
        minValidRssiDbm: Double = defaultMinValidRssiDbm,
        maxValidRssiDbm: Double = defaultMaxValidRssiDbm
    ) {
        self.processNoiseQ = (processNoiseQ.isFinite && processNoiseQ >= 0) ? processNoiseQ : Self.defaultProcessNoiseQ
        self.measurementNoiseR = (measurementNoiseR.isFinite && measurementNoiseR > 0) ? measurementNoiseR : Self.defaultMeasurementNoiseR
        self.txPowerDbm = txPowerDbm.isFinite ? txPowerDbm : Self.defaultTxPowerDbm
        self.pathLossExponent = (pathLossExponent.isFinite && pathLossExponent > 0) ? pathLossExponent : Self.defaultPathLossExponent
        self.minDistanceM = (minDistanceM.isFinite && minDistanceM >= 0) ? minDistanceM : Self.defaultMinDistanceM
        self.maxDistanceM = (maxDistanceM.isFinite && maxDistanceM >= self.minDistanceM) ? maxDistanceM : Self.defaultMaxDistanceM
        self.minValidRssiDbm = minValidRssiDbm.isFinite ? minValidRssiDbm : Self.defaultMinValidRssiDbm
        self.maxValidRssiDbm = maxValidRssiDbm.isFinite ? maxValidRssiDbm : Self.defaultMaxValidRssiDbm
    }

    /// Strictly validates `rssi` and `dtSec` and updates the Kalman state (matching `core/signal/kalman.mjs`).
    @discardableResult
    public mutating func tryUpdate(rssi: Double, dtSec: Double? = nil) throws -> RSSIReading {
        guard rssi.isFinite, rssi >= minValidRssiDbm, rssi <= maxValidRssiDbm else {
            throw SignalError.invalidRSSI(rssi)
        }
        if let dt = dtSec, (!dt.isFinite || dt <= 0) {
            throw SignalError.invalidDtSec(dt)
        }

        let k: Double
        let smoothed: Double
        let nextCovariance: Double

        if let previousX = estimate, let previousP = errorCovariance {
            let qEff = dtSec.map { processNoiseQ * $0 } ?? processNoiseQ
            let pPred = previousP + qEff
            let innovationCovariance = pPred + measurementNoiseR
            k = pPred / innovationCovariance
            smoothed = previousX + k * (rssi - previousX)
            nextCovariance = (1.0 - k) * pPred
        } else {
            smoothed = rssi
            nextCovariance = measurementNoiseR
            k = 1.0
        }

        estimate = smoothed
        errorCovariance = nextCovariance
        kalmanGain = k
        sampleCount += 1

        let meters = Self.distanceMeters(
            rssi: smoothed,
            txPowerDbm: txPowerDbm,
            pathLossExponent: pathLossExponent,
            minDistanceM: minDistanceM,
            maxDistanceM: maxDistanceM
        )
        let bucket = ProximityBucket.from(distanceMeters: meters)

        return RSSIReading(
            smoothedRSSI: smoothed,
            estimatedMeters: meters,
            proximity: bucket,
            covariance: nextCovariance,
            kalmanGain: k,
            sampleCount: sampleCount
        )
    }

    /// Non-throwing update for UI callers; clamps out-of-range RSSI to `[minValidRssiDbm, maxValidRssiDbm]`.
    @discardableResult
    public mutating func update(rssi: Double, dtSec: Double? = nil) -> RSSIReading {
        let safeRssi: Double
        if !rssi.isFinite {
            safeRssi = estimate ?? txPowerDbm
        } else {
            safeRssi = min(max(rssi, minValidRssiDbm), maxValidRssiDbm)
        }
        let safeDt: Double? = dtSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        return try! tryUpdate(rssi: safeRssi, dtSec: safeDt)
    }

    /// Convenience overload accepting integer CoreBluetooth RSSI values.
    @discardableResult
    public mutating func update(rssi: Int, dtSec: Double? = nil) -> RSSIReading {
        update(rssi: Double(rssi), dtSec: dtSec)
    }

    /// Resets filter state while preserving configuration parameters.
    public mutating func reset() {
        estimate = nil
        errorCovariance = nil
        sampleCount = 0
        kalmanGain = 0.0
    }

    /// Converts an RSSI value (dBm) to a clamped distance in meters via log-distance path loss.
    public static func distanceMeters(
        rssi: Double,
        txPowerDbm: Double = defaultTxPowerDbm,
        pathLossExponent: Double = defaultPathLossExponent,
        minDistanceM: Double = defaultMinDistanceM,
        maxDistanceM: Double = defaultMaxDistanceM
    ) -> Double {
        let n = (pathLossExponent.isFinite && pathLossExponent > 0) ? pathLossExponent : defaultPathLossExponent
        guard rssi.isFinite else { return maxDistanceM }
        let exponent = (txPowerDbm - rssi) / (10.0 * n)
        let rawMeters = pow(10.0, exponent)
        if !rawMeters.isFinite {
            return rawMeters > 0 ? maxDistanceM : minDistanceM
        }
        if rawMeters < minDistanceM { return minDistanceM }
        if rawMeters > maxDistanceM { return maxDistanceM }
        return rawMeters
    }
}

// MARK: - Compass Gating & Circular Heading Utilities (`core/signal/compass.mjs`)

/// Result of evaluating a target bearing against the device's forward compass cone.
public struct CompassGateResult: Equatable, Sendable {
    /// `true` when the target bearing is currently inside the (hysteresis-gated) cone.
    public let inGate: Bool
    /// Effective normalized compass heading in `[0, 360)`.
    public let headingDeg: Double
    /// Shortest signed angular error in `(-180, 180]` (`+` clockwise / right, `-` counter-clockwise / left).
    public let signedErrorDeg: Double
    /// Unsigned angular separation in `[0, 180]`.
    public let absErrorDeg: Double
    /// `signedErrorDeg / halfWindowDeg` (`0.0` dead center, `±1.0` gate edge).
    public let normalizedOffset: Double

    /// Convenience aliases for existing callers.
    public var signedDeltaDegrees: Double { signedErrorDeg }
    public var absoluteDeltaDegrees: Double { absErrorDeg }
    public var isInForwardCone: Bool { inGate }

    public init(
        inGate: Bool,
        headingDeg: Double,
        signedErrorDeg: Double,
        absErrorDeg: Double,
        normalizedOffset: Double
    ) {
        self.inGate = inGate
        self.headingDeg = headingDeg
        self.signedErrorDeg = signedErrorDeg
        self.absErrorDeg = absErrorDeg
        self.normalizedOffset = normalizedOffset
    }
}

/// Stateful compass bearing-window gate with hysteresis and optional circular EMA smoothing
/// (`core/signal/compass.mjs`).
///
/// Transition rules:
/// - `false -> true` when `absErrorDeg <= halfWindowDeg`
/// - `true -> false` when `absErrorDeg > halfWindowDeg + hysteresisDeg`
public struct CompassGate: Equatable, Sendable {
    public static let defaultHalfWindowDeg: Double = 22.5
    public static let defaultHysteresisDeg: Double = 3.0

    /// Half-width of the forward cone in degrees (default `22.5`, giving a `45°` total cone).
    public let halfWindowDeg: Double
    /// Extra exit margin in degrees to prevent boundary flicker (default `3.0`).
    public let hysteresisDeg: Double
    /// Optional circular EMA smoothing weight in `(0, 1]`; `nil` disables smoothing.
    public let smoothingAlpha: Double?

    /// Current gate state.
    public private(set) var inGate: Bool = false
    /// Most recent (optionally smoothed) compass heading in `[0, 360)`.
    public private(set) var smoothedHeadingDeg: Double?

    public init(
        halfWindowDeg: Double = defaultHalfWindowDeg,
        hysteresisDeg: Double = defaultHysteresisDeg,
        smoothingAlpha: Double? = nil
    ) {
        let clampedHalf = (halfWindowDeg.isFinite && halfWindowDeg > 0 && halfWindowDeg <= 180.0)
            ? halfWindowDeg
            : Self.defaultHalfWindowDeg
        let maxHysteresis = max(0.0, 180.0 - clampedHalf)
        let clampedHyst = (hysteresisDeg.isFinite && hysteresisDeg >= 0)
            ? min(hysteresisDeg, maxHysteresis)
            : Self.defaultHysteresisDeg
        self.halfWindowDeg = clampedHalf
        self.hysteresisDeg = clampedHyst
        if let alpha = smoothingAlpha, alpha.isFinite, alpha > 0, alpha <= 1.0 {
            self.smoothingAlpha = alpha
        } else {
            self.smoothingAlpha = nil
        }
    }

    /// Resets stateful hysteresis and smoothed heading.
    public mutating func reset() {
        inGate = false
        smoothedHeadingDeg = nil
    }

    /// Evaluates whether `targetBearingDeg` is inside the gated cone given a new compass heading sample.
    @discardableResult
    public mutating func evaluate(
        headingDeg: Double,
        targetBearingDeg: Double
    ) -> CompassGateResult {
        let rawHeading = Self.normalizeAngleDeg(headingDeg)
        let effectiveHeading: Double
        if let alpha = smoothingAlpha {
            if let prev = smoothedHeadingDeg {
                effectiveHeading = Self.circularEmaStepDeg(
                    prevHeadingDeg: prev,
                    newHeadingDeg: rawHeading,
                    alpha: alpha
                )
            } else {
                effectiveHeading = rawHeading
            }
        } else {
            effectiveHeading = rawHeading
        }
        smoothedHeadingDeg = effectiveHeading

        let signedError = Self.shortestSignedAngleDiffDeg(
            from: effectiveHeading,
            to: targetBearingDeg
        )
        let absError = abs(signedError)

        if inGate {
            if absError > halfWindowDeg + hysteresisDeg {
                inGate = false
            }
        } else {
            if absError <= halfWindowDeg {
                inGate = true
            }
        }

        return CompassGateResult(
            inGate: inGate,
            headingDeg: effectiveHeading,
            signedErrorDeg: signedError,
            absErrorDeg: absError,
            normalizedOffset: signedError / halfWindowDeg
        )
    }

    // MARK: - Stateless Circular Angle Utilities

    /// Normalizes any finite angle in degrees into `[0, 360)`.
    public static func normalizeAngleDeg(_ deg: Double) -> Double {
        let mod = deg.truncatingRemainder(dividingBy: 360.0)
        let normalized = mod < 0 ? mod + 360.0 : (mod == 0 ? 0.0 : mod)
        return normalized >= 360.0 ? 0.0 : normalized
    }

    /// Shortest signed angular difference `(toDeg - fromDeg)` in `(-180, 180]`.
    public static func shortestSignedAngleDiffDeg(from fromDeg: Double, to toDeg: Double) -> Double {
        let a = normalizeAngleDeg(fromDeg)
        let b = normalizeAngleDeg(toDeg)
        var diff = b - a
        if diff > 180.0 { diff -= 360.0 }
        if diff <= -180.0 { diff += 360.0 }
        return diff == 0 ? 0.0 : diff
    }

    /// Unsigned shortest angular distance between two bearings in `[0, 180]`.
    public static func angularDistanceDeg(_ aDeg: Double, _ bDeg: Double) -> Double {
        abs(shortestSignedAngleDiffDeg(from: aDeg, to: bDeg))
    }

    /// Stateless bearing window check (`core/signal/compass.mjs`).
    public static func isWithinBearingWindow(
        headingDeg: Double,
        targetBearingDeg: Double,
        halfWindowDeg: Double = defaultHalfWindowDeg
    ) -> CompassGateResult {
        let window = (halfWindowDeg.isFinite && halfWindowDeg > 0 && halfWindowDeg <= 180.0)
            ? halfWindowDeg
            : defaultHalfWindowDeg
        let normalizedHeading = normalizeAngleDeg(headingDeg)
        let signedError = shortestSignedAngleDiffDeg(from: normalizedHeading, to: targetBearingDeg)
        let absError = abs(signedError)
        return CompassGateResult(
            inGate: absError <= window,
            headingDeg: normalizedHeading,
            signedErrorDeg: signedError,
            absErrorDeg: absError,
            normalizedOffset: signedError / window
        )
    }

    /// Circular exponential moving average step via unit-vector averaging (`core/signal/compass.mjs`).
    public static func circularEmaStepDeg(
        prevHeadingDeg: Double,
        newHeadingDeg: Double,
        alpha: Double
    ) -> Double {
        let clampedAlpha = min(max(alpha, 1e-12), 1.0)
        let prevRad = normalizeAngleDeg(prevHeadingDeg) * .pi / 180.0
        let newRad = normalizeAngleDeg(newHeadingDeg) * .pi / 180.0

        let sinAvg = (1.0 - clampedAlpha) * sin(prevRad) + clampedAlpha * sin(newRad)
        let cosAvg = (1.0 - clampedAlpha) * cos(prevRad) + clampedAlpha * cos(newRad)

        if hypot(sinAvg, cosAvg) < 1e-12 {
            return normalizeAngleDeg(newHeadingDeg)
        }
        let angleDeg = atan2(sinAvg, cosAvg) * 180.0 / .pi
        return normalizeAngleDeg(angleDeg)
    }
}

// MARK: - HyperLogLog Passive BLE Crowd Estimator (`core/signal/hll.mjs`)

/// Deterministic crowd level bucket (`core/signal/hll.mjs`).
public enum CrowdLevel: String, Codable, Equatable, Hashable, Sendable {
    /// `< 50`
    case low = "LOW"
    /// `50...249`
    case moderate = "MODERATE"
    /// `250...999`
    case high = "HIGH"
    /// `>= 1000`
    case packed = "PACKED"

    public static func classify(
        estimatedCount: Int,
        moderateThreshold: Int = 50,
        highThreshold: Int = 250,
        packedThreshold: Int = 1000
    ) -> CrowdLevel {
        if estimatedCount >= packedThreshold { return .packed }
        if estimatedCount >= highThreshold { return .high }
        if estimatedCount >= moderateThreshold { return .moderate }
        return .low
    }
}

/// 64-bit HyperLogLog passive BLE crowd estimator (`core/signal/hll.mjs`).
///
/// Default precision `p = 11`:
/// - `m = 2048` `UInt8` registers (`2048 B` RAM, `2049 B` serialized `[precision, ...registers]`)
/// - Deterministic FNV-1a 64-bit + SplitMix64 finalizer (`hash64(normalizeBleAddress("AA:BB:CC:DD:EE:FF")) == 0xaf8dd0b76162d85f`)
/// - Flajolet bias-corrected estimation with LinearCounting small-range correction (`scalbn(1.0, -Int(r))`)
public struct HyperLogLogCrowdEstimator: Equatable, Sendable {
    public static let defaultPrecision: Int = 11
    public static let minPrecision: Int = 4
    public static let maxPrecision: Int = 16

    /// Precision `p` in `4...16` (default `11`).
    public let precision: Int
    /// Number of 1-byte registers (`m = 1 << precision`, default `2048`).
    public let registerCount: Int
    /// Register storage (`m` bytes, `2048 B` for default `p = 11`).
    public private(set) var registers: [UInt8]

    /// Register RAM footprint in bytes (`m`).
    public var memoryBytes: Int { registers.count }

    /// Serialized sketch footprint in bytes (`1 + m`, `2049 B` for default `p = 11`).
    public var serializedBytes: Int { 1 + registers.count }

    /// Theoretical relative standard error `1.04 / sqrt(m)`.
    public var theoreticalStandardError: Double {
        1.04 / sqrt(Double(registerCount))
    }

    public init(precision: Int = defaultPrecision) {
        let p = (Self.minPrecision...Self.maxPrecision).contains(precision)
            ? precision
            : Self.defaultPrecision
        self.precision = p
        self.registerCount = 1 << p
        self.registers = Array(repeating: 0, count: 1 << p)
    }

    /// Normalizes a BLE device address or identifier string matching `core/signal/hll.mjs`:
    /// trims whitespace, strips `:` and `-`, uppercases ASCII, and returns canonical UTF-8 bytes.
    public static func normalizeBleAddress(_ deviceAddr: String) -> Data {
        let trimmed = deviceAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(trimmed.utf8.count)
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v == 0x3A || v == 0x2D { continue } // ':' or '-'
            if v >= 0x61 && v <= 0x7A {
                bytes.append(UInt8(v - 32))
            } else {
                bytes.append(UInt8(v & 0xFF))
            }
        }
        return Data(bytes)
    }

    /// Deterministic 64-bit hash: FNV-1a 64-bit followed by SplitMix64 finalizer.
    ///
    /// Golden vector: `hash64(normalizeBleAddress("AA:BB:CC:DD:EE:FF")) == 0xaf8dd0b76162d85f`.
    public static func hash64(_ data: Data) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in data {
            h ^= UInt64(byte)
            h &*= 0x100000001b3
        }
        h ^= h >> 30
        h &*= 0xbf58476d1ce4e5b9
        h ^= h >> 27
        h &*= 0x94d049bb133111eb
        h ^= h >> 31
        return h
    }

    /// Counts leading zeros in the lower `width` bits (`1...64`) of `value` and returns `clz + 1`.
    /// Masks `value` to the lower `width` bits first so stray high bits never underflow `UInt8` (PARITY-FIX-1 D5).
    public static func rho64(_ value: UInt64, width: Int) -> UInt8 {
        precondition((1...64).contains(width))
        let mask: UInt64 = width == 64 ? UInt64.max : (UInt64(1) << width) - 1
        let masked = value & mask
        if masked == 0 { return UInt8(width + 1) }
        let clz = masked.leadingZeroBitCount - (64 - width)
        return UInt8(clz + 1)
    }

    /// HyperLogLog bias-correction constant `alpha_m` (Flajolet et al. 2007).
    public static func alphaForM(_ m: Int) -> Double {
        switch m {
        case 16: return 0.673
        case 32: return 0.697
        case 64: return 0.709
        default: return 0.7213 / (1.0 + 1.079 / Double(m))
        }
    }

    /// Records raw byte identifier data directly (matching `Uint8Array` path in `core/signal/hll.mjs`).
    public mutating func observe(data: Data) {
        guard !data.isEmpty else { return }
        let h = Self.hash64(data)
        insertHash(h)
    }

    /// Records a BLE device address or identifier string after `normalizeBleAddress`.
    public mutating func observe(address: String) {
        let normalized = Self.normalizeBleAddress(address)
        guard !normalized.isEmpty else { return }
        let h = Self.hash64(normalized)
        insertHash(h)
    }

    /// Convenience alias for `observe(address:)`.
    public mutating func observe(identifier: String) {
        observe(address: identifier)
    }

    /// Records a CoreBluetooth `UUID` identifier (normalized UUID string).
    public mutating func observe(deviceIdentifier: UUID) {
        observe(address: deviceIdentifier.uuidString)
    }

    /// Lossless union merge of another sketch with the same precision (element-wise max).
    public mutating func merge(_ other: HyperLogLogCrowdEstimator) throws {
        guard other.precision == precision else {
            throw SignalError.precisionMismatch(expected: precision, actual: other.precision)
        }
        for i in 0..<registerCount {
            if other.registers[i] > registers[i] {
                registers[i] = other.registers[i]
            }
        }
    }

    /// Resets all registers to zero.
    public mutating func reset() {
        for i in 0..<registerCount {
            registers[i] = 0
        }
    }

    /// Bias-corrected floating-point cardinality estimate with LinearCounting small-range correction.
    public var estimatedCountDouble: Double {
        let m = Double(registerCount)
        var invSum: Double = 0.0
        var zeroCount: Int = 0

        for r in registers {
            if r == 0 { zeroCount += 1 }
            invSum += scalbn(1.0, -Int(r))
        }

        let alpha = Self.alphaForM(registerCount)
        let rawEstimate = (alpha * m * m) / invSum

        if rawEstimate <= 2.5 * m, zeroCount > 0 {
            return m * log(m / Double(zeroCount))
        }
        return rawEstimate
    }

    /// Rounded integer cardinality estimate.
    public var estimatedCount: Int {
        Int(estimatedCountDouble.rounded())
    }

    /// Serializes to `[precision: UInt8, registers: [UInt8]]` (`1 + m` bytes, `2049 B` for `p = 11`).
    public func serialize() -> Data {
        var out = Data(capacity: 1 + registerCount)
        out.append(UInt8(precision))
        out.append(contentsOf: registers)
        return out
    }

    /// Deserializes a sketch produced by `serialize()`.
    public static func deserialize(_ data: Data) throws -> HyperLogLogCrowdEstimator {
        guard data.count >= 17 else {
            throw SignalError.invalidSerializedBuffer("buffer too short: \(data.count) bytes")
        }
        let p = Int(data[data.startIndex])
        guard (minPrecision...maxPrecision).contains(p) else {
            throw SignalError.invalidSerializedBuffer("invalid precision: \(p)")
        }
        let expectedCount = 1 + (1 << p)
        guard data.count == expectedCount else {
            throw SignalError.invalidSerializedBuffer(
                "expected \(expectedCount) bytes for p=\(p), got \(data.count)"
            )
        }
        var estimator = HyperLogLogCrowdEstimator(precision: p)
        estimator.registers = Array(data.dropFirst())
        return estimator
    }

    private mutating func insertHash(_ h: UInt64) {
        let shift = 64 - precision
        let idx = Int(h >> shift)
        let remMask: UInt64 = (UInt64(1) << shift) - 1
        let w = h & remMask
        let rank = Self.rho64(w, width: shift)
        if rank > registers[idx] {
            registers[idx] = rank
        }
    }
}

/// Backwards-compatible alias for callers referencing `HyperLogLogEstimator`.
public typealias HyperLogLogEstimator = HyperLogLogCrowdEstimator

// MARK: - Per-Stage Crowd Aggregation (`StageCrowdAggregator` in `core/signal/hll.mjs`)

/// Per-stage HLL estimate output.
public struct StageCrowdEstimate: Equatable, Sendable {
    public let stageId: String
    public let estimatedCount: Int
    public let crowdLevel: CrowdLevel
    public let memoryBytes: Int

    public init(
        stageId: String,
        estimatedCount: Int,
        crowdLevel: CrowdLevel,
        memoryBytes: Int
    ) {
        self.stageId = stageId
        self.estimatedCount = estimatedCount
        self.crowdLevel = crowdLevel
        self.memoryBytes = memoryBytes
    }
}

/// Festival-wide deduplicated HLL union estimate output.
public struct TotalCrowdEstimate: Equatable, Sendable {
    public let estimatedCount: Int
    public let crowdLevel: CrowdLevel
    public let stageCount: Int
    public let totalMemoryBytes: Int

    public init(
        estimatedCount: Int,
        crowdLevel: CrowdLevel,
        stageCount: Int,
        totalMemoryBytes: Int
    ) {
        self.estimatedCount = estimatedCount
        self.crowdLevel = crowdLevel
        self.stageCount = stageCount
        self.totalMemoryBytes = totalMemoryBytes
    }
}

/// Per-stage passive BLE crowd aggregator using one `HyperLogLogCrowdEstimator` per stage.
public struct StageCrowdAggregator: Equatable, Sendable {
    public let precision: Int
    public let moderateThreshold: Int
    public let highThreshold: Int
    public let packedThreshold: Int

    private var stages: [String: HyperLogLogCrowdEstimator] = [:]

    public init(
        precision: Int = HyperLogLogCrowdEstimator.defaultPrecision,
        moderateThreshold: Int = 50,
        highThreshold: Int = 250,
        packedThreshold: Int = 1000
    ) {
        self.precision = (HyperLogLogCrowdEstimator.minPrecision...HyperLogLogCrowdEstimator.maxPrecision)
            .contains(precision) ? precision : HyperLogLogCrowdEstimator.defaultPrecision
        self.moderateThreshold = moderateThreshold
        self.highThreshold = highThreshold
        self.packedThreshold = packedThreshold
    }

    /// Records a passively observed BLE device address string under `stageId`.
    public mutating func observe(stageId: String, deviceAddress: String) {
        guard !stageId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var sketch = stages[stageId] ?? HyperLogLogCrowdEstimator(precision: precision)
        sketch.observe(address: deviceAddress)
        stages[stageId] = sketch
    }

    /// Records raw BLE address bytes under `stageId`.
    public mutating func observe(stageId: String, deviceData: Data) {
        guard !stageId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var sketch = stages[stageId] ?? HyperLogLogCrowdEstimator(precision: precision)
        sketch.observe(data: deviceData)
        stages[stageId] = sketch
    }

    /// Records a CoreBluetooth `UUID` under `stageId`.
    public mutating func observe(stageId: String, deviceIdentifier: UUID) {
        observe(stageId: stageId, deviceAddress: deviceIdentifier.uuidString)
    }

    /// Merges an external HLL sketch into `stageId`.
    public mutating func mergeStageSketch(
        stageId: String,
        sketch: HyperLogLogCrowdEstimator
    ) throws {
        guard !stageId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SignalError.invalidParameter("stageId must be non-empty")
        }
        var current = stages[stageId] ?? HyperLogLogCrowdEstimator(precision: precision)
        try current.merge(sketch)
        stages[stageId] = current
    }

    /// Estimates unique crowd count and level for a single stage.
    public func estimateStage(_ stageId: String) -> StageCrowdEstimate {
        guard let sketch = stages[stageId] else {
            return StageCrowdEstimate(
                stageId: stageId,
                estimatedCount: 0,
                crowdLevel: classify(0),
                memoryBytes: 0
            )
        }
        let count = sketch.estimatedCount
        return StageCrowdEstimate(
            stageId: stageId,
            estimatedCount: count,
            crowdLevel: classify(count),
            memoryBytes: sketch.memoryBytes
        )
    }

    /// Returns per-stage estimates sorted by `stageId`.
    public func estimateAllStages() -> [StageCrowdEstimate] {
        stages.keys.sorted().map { estimateStage($0) }
    }

    /// Estimates deduplicated unique devices across all stages via HLL union.
    public func estimateTotalUnique() -> TotalCrowdEstimate {
        var union = HyperLogLogCrowdEstimator(precision: precision)
        var totalMemory = 0
        for sketch in stages.values {
            try? union.merge(sketch)
            totalMemory += sketch.memoryBytes
        }
        let count = union.estimatedCount
        return TotalCrowdEstimate(
            estimatedCount: count,
            crowdLevel: classify(count),
            stageCount: stages.count,
            totalMemoryBytes: totalMemory
        )
    }

    /// Resets a single stage sketch.
    public mutating func reset(stageId: String) {
        stages.removeValue(forKey: stageId)
    }

    /// Resets all stage sketches.
    public mutating func resetAll() {
        stages.removeAll()
    }

    private func classify(_ count: Int) -> CrowdLevel {
        CrowdLevel.classify(
            estimatedCount: count,
            moderateThreshold: moderateThreshold,
            highThreshold: highThreshold,
            packedThreshold: packedThreshold
        )
    }
}

/// Backwards-compatible alias for callers referencing `StageCrowdEstimator`.
public typealias StageCrowdEstimator = StageCrowdAggregator

// MARK: - Friend Direction Math (LOW-1, BLE-SPEC v1.3 §5.3 & §7.3)

/// Great-circle initial bearing, relative compass arrow angle, Haversine distance,
/// and 1.1 m coordinate quantization matching `fixtures/ble-v1.3.json`.
public enum FriendDirectionMath {
    /// Mean Earth radius in meters (`R = 6,371,000 m`, SPEC §7.3).
    public static let earthRadiusMeters: Double = 6_371_000.0

    /// Great-circle initial bearing from `(fromLat, fromLon)` to `(toLat, toLon)` normalized to `[0, 360)`.
    public static func greatCircleBearingDegrees(
        fromLat: Double,
        fromLon: Double,
        toLat: Double,
        toLon: Double
    ) -> Double {
        let phi1 = fromLat * .pi / 180.0
        let phi2 = toLat * .pi / 180.0
        let dLambda = (toLon - fromLon) * .pi / 180.0

        let y = sin(dLambda) * cos(phi2)
        let x = cos(phi1) * sin(phi2) - sin(phi1) * cos(phi2) * cos(dLambda)
        let thetaDeg = atan2(y, x) * 180.0 / .pi
        return CompassGate.normalizeAngleDeg(thetaDeg)
    }

    /// Relative arrow rotation angle `(bearing - compassHeading + 360) mod 360` in `[0, 360)`.
    public static func relativeArrowDegrees(
        bearingDegrees: Double,
        compassHeadingDegrees: Double
    ) -> Double {
        CompassGate.normalizeAngleDeg(bearingDegrees - compassHeadingDegrees)
    }

    /// Great-circle Haversine distance in meters (`R = 6,371,000 m`).
    public static func haversineDistanceMeters(
        fromLat: Double,
        fromLon: Double,
        toLat: Double,
        toLon: Double
    ) -> Double {
        let phi1 = fromLat * .pi / 180.0
        let phi2 = toLat * .pi / 180.0
        let dPhi = (toLat - fromLat) * .pi / 180.0
        let dLambda = (toLon - fromLon) * .pi / 180.0

        let sinHalfPhi = sin(dPhi / 2.0)
        let sinHalfLambda = sin(dLambda / 2.0)
        let a = sinHalfPhi * sinHalfPhi + cos(phi1) * cos(phi2) * sinHalfLambda * sinHalfLambda
        let clampedA = min(max(a, 0.0), 1.0)
        let c = 2.0 * atan2(sqrt(clampedA), sqrt(max(0.0, 1.0 - clampedA)))
        return earthRadiusMeters * c
    }

    /// Quantizes degrees into `1e-7` deg rounded to the nearest `100` (≈ 1.1 m) per SPEC §5.3.
    public static func quantizeCoordE7(_ degrees: Double) -> Int32 {
        let roundedHundreds = (degrees * 1e7 / 100.0).rounded() * 100.0
        return Int32(clamping: Int64(roundedHundreds))
    }
}
