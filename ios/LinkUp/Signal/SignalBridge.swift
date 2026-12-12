import Foundation

// MARK: - RSSI 1D Kalman Filter & Log-Distance Path Loss

/// Result of a single RSSI Kalman filter update.
public struct RSSIReading: Equatable, Sendable {
    /// Smoothed RSSI in dBm.
    public let smoothedRSSI: Double
    /// Estimated line-of-sight distance in meters via log-distance path loss.
    public let estimatedMeters: Double

    public init(smoothedRSSI: Double, estimatedMeters: Double) {
        self.smoothedRSSI = smoothedRSSI
        self.estimatedMeters = estimatedMeters
    }
}

/// Pure, deterministic 1D Kalman filter for BLE RSSI smoothing and log-distance estimation.
///
/// Uses a constant-state scalar Kalman model (`A = 1`, `H = 1`) paired with the standard
/// log-distance path-loss model:
/// `d = 10 ^ ((txPower - rssi) / (10 * n))`.
public struct RSSIKalmanFilter: Equatable, Sendable {
    /// Calibrated RSSI at 1 meter in dBm (default `-59.0`).
    public let txPower: Double
    /// Path-loss exponent `n` (default `2.2` for open outdoor / festival environments).
    public let pathLossExponent: Double
    /// Process noise variance `Q` (default `0.125`).
    public let processNoise: Double
    /// Measurement noise variance `R` (default `4.0`).
    public let measurementNoise: Double

    private var estimate: Double?
    private var errorCovariance: Double

    /// Current smoothed RSSI in dBm, if at least one measurement has been processed.
    public var currentRSSI: Double? { estimate }

    /// Current estimated distance in meters, if at least one measurement has been processed.
    public var estimatedMeters: Double? {
        guard let rssi = estimate else { return nil }
        return Self.distanceMeters(
            rssi: rssi,
            txPower: txPower,
            pathLossExponent: pathLossExponent
        )
    }

    public init(
        txPower: Double = -59.0,
        pathLossExponent: Double = 2.2,
        processNoise: Double = 0.125,
        measurementNoise: Double = 4.0,
        initialErrorCovariance: Double = 1.0
    ) {
        self.txPower = txPower
        self.pathLossExponent = pathLossExponent > 0 ? pathLossExponent : 2.2
        self.processNoise = max(0.0, processNoise)
        self.measurementNoise = max(1e-6, measurementNoise)
        self.errorCovariance = max(1e-6, initialErrorCovariance)
    }

    /// Incorporates a new RSSI measurement (dBm) and returns the smoothed RSSI and distance.
    @discardableResult
    public mutating func update(rssi: Double) -> RSSIReading {
        let smoothed: Double
        if let previous = estimate {
            let predictedCovariance = errorCovariance + processNoise
            let kalmanGain = predictedCovariance / (predictedCovariance + measurementNoise)
            smoothed = previous + kalmanGain * (rssi - previous)
            errorCovariance = (1.0 - kalmanGain) * predictedCovariance
        } else {
            smoothed = rssi
            errorCovariance = measurementNoise
        }

        estimate = smoothed
        let meters = Self.distanceMeters(
            rssi: smoothed,
            txPower: txPower,
            pathLossExponent: pathLossExponent
        )
        return RSSIReading(smoothedRSSI: smoothed, estimatedMeters: meters)
    }

    /// Convenience overload accepting integer CoreBluetooth RSSI values.
    @discardableResult
    public mutating func update(rssi: Int) -> RSSIReading {
        update(rssi: Double(rssi))
    }

    /// Resets the filter state while preserving configuration parameters.
    public mutating func reset(initialErrorCovariance: Double = 1.0) {
        estimate = nil
        errorCovariance = max(1e-6, initialErrorCovariance)
    }

    /// Computes estimated distance in meters using the log-distance path-loss formula.
    public static func distanceMeters(
        rssi: Double,
        txPower: Double = -59.0,
        pathLossExponent: Double = 2.2
    ) -> Double {
        let n = pathLossExponent > 0 ? pathLossExponent : 2.2
        let exponent = (txPower - rssi) / (10.0 * n)
        let rawMeters = pow(10.0, exponent)
        guard rawMeters.isFinite, rawMeters >= 0 else { return 0.0 }
        return rawMeters
    }
}

// MARK: - Compass Cone Gating

/// Result of evaluating a target bearing against the device's forward compass cone.
public struct CompassGateResult: Equatable, Sendable {
    /// Shortest signed angular delta in degrees (`[-180, 180]`).
    /// Positive means target is clockwise (to the right) of the device heading;
    /// negative means counter-clockwise (to the left).
    public let signedDeltaDegrees: Double
    /// Absolute angular separation in degrees (`[0, 180]`).
    public let absoluteDeltaDegrees: Double
    /// `true` when `absoluteDeltaDegrees <= halfAngleDegrees`.
    public let isInForwardCone: Bool

    public init(
        signedDeltaDegrees: Double,
        absoluteDeltaDegrees: Double,
        isInForwardCone: Bool
    ) {
        self.signedDeltaDegrees = signedDeltaDegrees
        self.absoluteDeltaDegrees = absoluteDeltaDegrees
        self.isInForwardCone = isInForwardCone
    }
}

/// Pure angular gate checking whether a target bearing falls within the device's forward cone.
public struct CompassGate: Equatable, Sendable {
    /// Half-angle of the forward cone in degrees (default `30.0`, giving a `60°` total cone).
    public let halfAngleDegrees: Double

    public init(halfAngleDegrees: Double = 30.0) {
        self.halfAngleDegrees = min(180.0, max(0.0, halfAngleDegrees))
    }

    /// Evaluates whether `targetBearingDegrees` lies inside the forward cone around `headingDegrees`.
    /// Both inputs are normalized into `[0, 360)`.
    public func evaluate(
        headingDegrees: Double,
        targetBearingDegrees: Double
    ) -> CompassGateResult {
        let signed = Self.signedAngularDelta(
            from: headingDegrees,
            to: targetBearingDegrees
        )
        let absolute = abs(signed)
        return CompassGateResult(
            signedDeltaDegrees: signed,
            absoluteDeltaDegrees: absolute,
            isInForwardCone: absolute <= halfAngleDegrees
        )
    }

    /// Normalizes an angle in degrees into `[0, 360)`.
    public static func normalizeAngle(_ degrees: Double) -> Double {
        let mod = degrees.truncatingRemainder(dividingBy: 360.0)
        let normalized = mod < 0 ? mod + 360.0 : mod
        // Avoid returning 360.0 due to floating-point rounding on tiny negative values.
        return normalized >= 360.0 ? 0.0 : normalized
    }

    /// Returns the shortest signed angular difference from `headingDegrees` to `targetBearingDegrees`
    /// in `[-180, 180]`.
    public static func signedAngularDelta(
        from headingDegrees: Double,
        to targetBearingDegrees: Double
    ) -> Double {
        let h = normalizeAngle(headingDegrees)
        let t = normalizeAngle(targetBearingDegrees)
        let diff = normalizeAngle(t - h)
        return diff > 180.0 ? diff - 360.0 : diff
    }
}

// MARK: - HyperLogLog Passive BLE Crowd Estimator

/// 10-bit HyperLogLog cardinality estimator (`p = 10`, `m = 1024` `UInt8` registers = 1 KB).
///
/// Estimates unique nearby BLE devices (including non-LinkUp devices) using deterministic
/// FNV-1a + SplitMix64 64-bit hashing and Flajolet bias-corrected estimation.
public struct HyperLogLogEstimator: Equatable, Sendable {
    /// Precision `p` (number of index bits).
    public static let precision: Int = 10
    /// Number of 1-byte registers (`2^10 = 1024`, exactly 1 KB).
    public static let registerCount: Int = 1 << precision
    /// Standard HyperLogLog bias correction constant `alpha_m` for `m = 1024`.
    public static let alphaM: Double = 0.7213 / (1.0 + 1.079 / Double(registerCount))

    /// 1 KB register array (`1024` `UInt8` elements).
    public private(set) var registers: [UInt8]

    public init() {
        self.registers = Array(repeating: 0, count: Self.registerCount)
    }

    /// Records a raw byte identifier (e.g., BLE peripheral UUID bytes or address bytes).
    public mutating func observe(data: Data) {
        let hash = Self.hash64(data)
        insertHash(hash)
    }

    /// Records a string identifier (e.g., `peripheral.identifier.uuidString`).
    public mutating func observe(identifier: String) {
        observe(data: Data(identifier.utf8))
    }

    /// Records a CoreBluetooth `UUID` identifier (works for both LinkUp and non-LinkUp devices).
    public mutating func observe(deviceIdentifier: UUID) {
        var uuid = deviceIdentifier.uuid
        let data = withUnsafeBytes(of: &uuid) { Data($0) }
        observe(data: data)
    }

    /// Merges another `HyperLogLogEstimator` into this one (exact HLL set union via element-wise max).
    public mutating func merge(_ other: HyperLogLogEstimator) {
        for i in 0..<Self.registerCount {
            if other.registers[i] > registers[i] {
                registers[i] = other.registers[i]
            }
        }
    }

    /// Resets all 1024 registers to zero.
    public mutating func reset() {
        for i in 0..<Self.registerCount {
            registers[i] = 0
        }
    }

    /// Bias-corrected floating-point cardinality estimate.
    public var estimatedCountDouble: Double {
        let m = Double(Self.registerCount)
        var harmonicDenominator: Double = 0.0
        var zeroRegisters: Int = 0

        for register in registers {
            if register == 0 {
                zeroRegisters += 1
            }
            harmonicDenominator += scalbn(1.0, -Int(register))
        }

        let rawEstimate = Self.alphaM * m * m / harmonicDenominator

        // Small-range correction (Linear Counting) per Flajolet et al.
        if rawEstimate <= 2.5 * m, zeroRegisters > 0 {
            return m * log(m / Double(zeroRegisters))
        }

        return rawEstimate
    }

    /// Rounded integer cardinality estimate.
    public var estimatedCount: Int {
        Int(estimatedCountDouble.rounded())
    }

    /// Deterministic 64-bit hash: FNV-1a followed by SplitMix64 finalizer for uniform bit avalanche.
    public static func hash64(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return splitMix64(hash)
    }

    /// SplitMix64 mixing function for uniform 64-bit distribution.
    public static func splitMix64(_ value: UInt64) -> UInt64 {
        var x = value &+ 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        return x ^ (x >> 31)
    }

    private mutating func insertHash(_ hash: UInt64) {
        let index = Int(hash >> (64 - Self.precision))
        // Shift out the `p` index bits and set a sentinel 1-bit at position `p - 1`
        // so `leadingZeroBitCount` is bounded to `0...(64 - p)` (0...54) and `rho` is in `1...55`.
        let remaining = (hash << Self.precision) | (UInt64(1) << (Self.precision - 1))
        let rho = UInt8(remaining.leadingZeroBitCount + 1)
        if rho > registers[index] {
            registers[index] = rho
        }
    }
}

/// Per-stage aggregator managing independent 1 KB `HyperLogLogEstimator` instances.
public struct StageCrowdEstimator: Equatable, Sendable {
    private var estimatorsByStage: [String: HyperLogLogEstimator] = [:]

    public init() {}

    /// Records a passively observed BLE device identifier under the given festival stage.
    public mutating func observe(deviceIdentifier: UUID, forStage stage: String) {
        var estimator = estimatorsByStage[stage] ?? HyperLogLogEstimator()
        estimator.observe(deviceIdentifier: deviceIdentifier)
        estimatorsByStage[stage] = estimator
    }

    /// Records a string BLE device identifier under the given festival stage.
    public mutating func observe(identifier: String, forStage stage: String) {
        var estimator = estimatorsByStage[stage] ?? HyperLogLogEstimator()
        estimator.observe(identifier: identifier)
        estimatorsByStage[stage] = estimator
    }

    /// Returns the estimated unique BLE device count for a single stage.
    public func estimatedCount(forStage stage: String) -> Int {
        estimatorsByStage[stage]?.estimatedCount ?? 0
    }

    /// Returns the unioned estimated unique BLE device count across all tracked stages.
    public func totalEstimatedCount() -> Int {
        var combined = HyperLogLogEstimator()
        for estimator in estimatorsByStage.values {
            combined.merge(estimator)
        }
        return combined.estimatedCount
    }

    /// Returns a snapshot of stage name -> estimated HLL count.
    public func countsByStage() -> [String: Int] {
        estimatorsByStage.mapValues { $0.estimatedCount }
    }

    /// Resets the estimator for a single stage.
    public mutating func reset(stage: String) {
        estimatorsByStage.removeValue(forKey: stage)
    }

    /// Resets all stage estimators.
    public mutating func resetAll() {
        estimatorsByStage.removeAll()
    }
}
