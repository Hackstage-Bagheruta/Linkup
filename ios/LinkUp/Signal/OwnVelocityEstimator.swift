import Foundation

/// The phone's own ground velocity (east/north, m/s), one input of the near-field velocity direction solver
/// (feat/uwb-direction-algo): range-rate + both phones' velocities → bearing. RAM only, never sent from here.
///
/// `sigmaMps` is the 2D RMS error of the vector (sqrt of along-track² + cross-track² 1-sigma terms), so it is
/// at least as wide as either per-axis sigma. When the heading is unusable the walking speed is known but the
/// direction is not: the vector is reported as (0, 0) with `sigmaMps` covering the whole unknown speed.
public struct OwnVelocity: Equatable, Sendable {
    /// Contract spellings for logs: `gps` · `pdr` · `stationary`.
    public enum Source: String, Equatable, Sendable, CaseIterable {
        case gps
        case pdr
        case stationary
    }

    public var eastMps: Double
    public var northMps: Double
    public var sigmaMps: Double
    public var source: Source
    public var isStationary: Bool
    public var tsMs: Int64

    public init(eastMps: Double, northMps: Double, sigmaMps: Double, source: Source, isStationary: Bool, tsMs: Int64) {
        self.eastMps = eastMps
        self.northMps = northMps
        self.sigmaMps = sigmaMps
        self.source = source
        self.isStationary = isStationary
        self.tsMs = tsMs
    }

    public var speedMps: Double { (eastMps * eastMps + northMps * northMps).squareRoot() }
}

/// Pure, deterministic own-velocity fusion: no CoreLocation / CoreMotion types in the API, only timestamped
/// samples (milliseconds, one clock for all inputs). `OwnVelocitySource` feeds it from the live sensors while
/// Find is open; tests feed synthetic sequences.
///
/// Sources, in order of preference:
/// 0. **Stationary** — the step detector is alive and no step for `stationaryAfterMs` (beats a lagging GPS speed).
/// 1. **GPS Doppler velocity** — `speed`/`course` of a fresh fix whose `speedAccuracy` and `courseAccuracy` are
///    valid and good, and `speed > 0.5 m/s` (below that, course is noise).
/// 2. **PDR** — step cadence (from the step detector) × step length along the device heading. Step length is a
///    cadence model until CMPedometer pace or a good GPS fix calibrates it. Assumes the phone is held in front of
///    the walker (it is: the Find screen is open), so the heading is the walking direction ± a body allowance.
/// Otherwise `nil` (no claim): e.g. motion just started, or no motion data at all.
public struct OwnVelocityEstimator: Equatable, Sendable {
    // MARK: Contract constants

    /// GPS velocity is used only above this speed (course is meaningless near zero).
    public static let gpsMinSpeedMps = 0.5
    /// GPS `speedAccuracy` (1-sigma, m/s) at or below which the Doppler speed counts as good.
    public static let gpsMaxSpeedAccuracyMps = 0.7
    /// GPS `courseAccuracy` (degrees) at or below which the course counts as good.
    public static let gpsMaxCourseAccuracyDeg = 30.0
    /// A GPS fix older than this no longer describes the current velocity (fixes arrive ≈ 1 Hz in Find).
    public static let gpsMaxAgeMs: Int64 = 2_500
    /// No step for this long (with the detector alive) → stationary.
    public static let stationaryAfterMs: Int64 = 1_500
    /// Window over which cadence is measured from step events.
    public static let cadenceWindowMs: Int64 = 3_000
    /// The step detector counts as alive while motion samples are newer than this.
    public static let motionAliveMs: Int64 = 1_000
    /// A heading older than this is not used for PDR.
    public static let headingMaxAgeMs: Int64 = 2_000
    /// A pedometer pace older than this is not used to calibrate the step length.
    public static let pedometerMaxAgeMs: Int64 = 5_000
    /// Plausible step length range (m); calibrations outside it are clamped.
    public static let stepLengthMinM = 0.4
    public static let stepLengthMaxM = 1.0
    /// Relative 1-sigma error of the step length: cadence model only / calibrated by pace or GPS.
    public static let stepLengthRelErrModel = 0.15
    public static let stepLengthRelErrCalibrated = 0.08
    /// Fixed 1-sigma floor on PDR speed (cadence jitter, partial steps), m/s.
    public static let pdrSpeedFloorMps = 0.1
    /// Allowance for magnetic vs true north when only a magnetic heading is available (declination unknown).
    public static let magneticDeclinationAllowanceDeg = 10.0
    /// Allowance for the phone not pointing exactly along the walking direction.
    public static let bodyOffsetAllowanceDeg = 10.0
    /// Residual velocity of a person standing still (sway, shuffling), m/s.
    public static let stationarySigmaMps = 0.15
    /// GPS course accuracy assumed when the platform reports it as valid but zero.
    public static let gpsCourseAccuracyFloorDeg = 2.0
    /// EMA weight of a new step-length calibration.
    public static let stepLengthCalibrationAlpha = 0.2

    // MARK: Inputs

    /// One CoreLocation fix. Negative values mean "invalid", as CLLocation reports them.
    public struct GpsSample: Equatable, Sendable {
        public var tsMs: Int64
        public var speedMps: Double
        public var courseDeg: Double
        public var speedAccuracyMps: Double
        public var courseAccuracyDeg: Double

        public init(tsMs: Int64, speedMps: Double, courseDeg: Double, speedAccuracyMps: Double, courseAccuracyDeg: Double) {
            self.tsMs = tsMs
            self.speedMps = speedMps
            self.courseDeg = courseDeg
            self.speedAccuracyMps = speedAccuracyMps
            self.courseAccuracyDeg = courseAccuracyDeg
        }
    }

    /// One compass sample: degrees clockwise from north; `isTrueNorth` false = magnetic. Negative accuracy = invalid.
    public struct HeadingSample: Equatable, Sendable {
        public var tsMs: Int64
        public var headingDeg: Double
        public var isTrueNorth: Bool
        public var accuracyDeg: Double

        public init(tsMs: Int64, headingDeg: Double, isTrueNorth: Bool, accuracyDeg: Double) {
            self.tsMs = tsMs
            self.headingDeg = headingDeg
            self.isTrueNorth = isTrueNorth
            self.accuracyDeg = accuracyDeg
        }
    }

    /// One CMPedometer update: current pace (s/m) and cadence (steps/s), either may be missing.
    public struct PedometerSample: Equatable, Sendable {
        public var tsMs: Int64
        public var paceSecPerM: Double?
        public var cadenceStepsPerSec: Double?

        public init(tsMs: Int64, paceSecPerM: Double?, cadenceStepsPerSec: Double?) {
            self.tsMs = tsMs
            self.paceSecPerM = paceSecPerM
            self.cadenceStepsPerSec = cadenceStepsPerSec
        }
    }

    // MARK: State (RAM only)

    public private(set) var lastGps: GpsSample?
    public private(set) var lastHeading: HeadingSample?
    /// Step event times inside the cadence window (oldest first).
    public private(set) var stepTimesMs: [Int64] = []
    public private(set) var lastStepMs: Int64?
    public private(set) var motionFirstMs: Int64?
    public private(set) var motionLastMs: Int64?
    /// Learned step length (m); nil = cadence model.
    public private(set) var calibratedStepLengthM: Double?
    /// PDR travel since this estimator was created, metres: the sum of the step lengths of the steps the detector
    /// fired. Dead reckoning, ±`stepLengthRelErrModel` (15%) uncalibrated — good enough for the guidance's 1.68 m
    /// floor and the latch's 3 m travel budget, and never used as a position. `OwnVelocitySource.start()` creates a
    /// new estimator, so every Find session measures its own walk.
    public private(set) var travelM: Double = 0
    public private(set) var stepDetector = StepDetector()

    public init() {}

    // MARK: Ingest

    public mutating func ingest(gps s: GpsSample) {
        lastGps = s
        // A good GPS speed while walking calibrates the step length (used when GPS degrades later).
        if Self.gpsUsable(s), let cadence = cadenceHz(nowMs: s.tsMs), cadence > 0 {
            calibrateStepLength(s.speedMps / cadence)
        }
    }

    public mutating func ingest(heading s: HeadingSample) {
        guard s.headingDeg.isFinite, s.headingDeg >= 0 else { return }
        lastHeading = s
    }

    public mutating func ingest(pedometer s: PedometerSample) {
        guard let pace = s.paceSecPerM, pace > 0, pace.isFinite,
              let cadence = s.cadenceStepsPerSec, cadence > 0, cadence.isFinite else { return }
        calibrateStepLength(1 / (pace * cadence))
    }

    /// One step event (from `StepDetector` or any other detector).
    ///
    /// Also advances `travelM` by one step length, so the Find guidance and the bearing latch have a distance to
    /// measure against (UWB-GUIDED-TURN): the WALKING floor (1.68 m) and the latch's travel budget are both in
    /// metres of WALKING, which is what a step accumulator measures, not a GPS displacement (5–10 m of noise).
    public mutating func ingest(stepAtMs t: Int64) {
        noteMotion(t)
        lastStepMs = t
        stepTimesMs.append(t)
        stepTimesMs.removeAll { $0 < t - Self.cadenceWindowMs }
        // The same step length the PDR branch multiplies by cadence, so travel and speed cannot disagree. The first
        // step of a walk has no cadence yet (that needs two steps) and is charged the shortest plausible length.
        let stepLength = calibratedStepLengthM
            ?? cadenceHz(nowMs: t).map { Self.modelStepLengthM(cadenceHz: $0) }
            ?? Self.stepLengthMinM
        travelM += stepLength
    }

    /// One device-motion sample: user acceleration along gravity (g, up positive). Runs the step detector and keeps
    /// the "detector alive" clock that stationary detection needs.
    public mutating func ingest(verticalAccelG a: Double, atMs t: Int64) {
        noteMotion(t)
        if stepDetector.feed(verticalAccelG: a, atMs: t) { ingest(stepAtMs: t) }
    }

    private mutating func noteMotion(_ t: Int64) {
        if motionFirstMs == nil { motionFirstMs = t }
        motionLastMs = max(motionLastMs ?? t, t)
    }

    private mutating func calibrateStepLength(_ raw: Double) {
        guard raw.isFinite, raw > 0 else { return }
        let clamped = min(max(raw, Self.stepLengthMinM), Self.stepLengthMaxM)
        if let prev = calibratedStepLengthM {
            calibratedStepLengthM = prev + Self.stepLengthCalibrationAlpha * (clamped - prev)
        } else {
            calibratedStepLengthM = clamped
        }
    }

    // MARK: Derived

    static func gpsUsable(_ s: GpsSample) -> Bool {
        s.speedMps.isFinite && s.speedMps > gpsMinSpeedMps &&
            s.courseDeg.isFinite && s.courseDeg >= 0 &&
            s.speedAccuracyMps >= 0 && s.speedAccuracyMps <= gpsMaxSpeedAccuracyMps &&
            s.courseAccuracyDeg >= 0 && s.courseAccuracyDeg <= gpsMaxCourseAccuracyDeg
    }

    /// Steps/s over the cadence window; nil with fewer than 2 steps or when the last step is stale.
    public func cadenceHz(nowMs: Int64) -> Double? {
        guard let last = lastStepMs, nowMs - last < Self.stationaryAfterMs else { return nil }
        let recent = stepTimesMs.filter { $0 >= nowMs - Self.cadenceWindowMs && $0 <= nowMs }
        guard recent.count >= 2, let first = recent.first, let lastIn = recent.last, lastIn > first else { return nil }
        return Double(recent.count - 1) / (Double(lastIn - first) / 1000)
    }

    /// Cadence model when uncalibrated: 0.55 m at 1.5 Hz, 0.65 m at 2 Hz, 0.75 m at 2.5 Hz.
    public static func modelStepLengthM(cadenceHz: Double) -> Double {
        min(max(0.25 + 0.2 * cadenceHz, stepLengthMinM), stepLengthMaxM)
    }

    /// Heading 1-sigma (degrees) for PDR direction, or nil when the heading is unusable.
    public static func headingSigmaDeg(_ h: HeadingSample) -> Double? {
        guard h.accuracyDeg >= 0, h.accuracyDeg.isFinite else { return nil }
        let declination = h.isTrueNorth ? 0 : magneticDeclinationAllowanceDeg
        return (h.accuracyDeg * h.accuracyDeg + declination * declination +
                bodyOffsetAllowanceDeg * bodyOffsetAllowanceDeg).squareRoot()
    }

    /// 2D RMS error of a vector with along-track sigma `speedSigma` and direction sigma `dirSigmaDeg` at `speed`.
    /// The cross-track term is capped at the speed itself (a direction error cannot move the vector further than
    /// a full reversal's RMS, and a cap keeps huge degree values honest instead of absurd).
    static func vectorSigma(speed: Double, speedSigma: Double, dirSigmaDeg: Double) -> Double {
        let cross = min(speed * dirSigmaDeg * .pi / 180, speed)
        return (speedSigma * speedSigma + cross * cross).squareRoot()
    }

    private static func vector(speed: Double, bearingDeg: Double) -> (east: Double, north: Double) {
        let r = bearingDeg * .pi / 180
        return (speed * sin(r), speed * cos(r))
    }

    // MARK: Estimate

    /// Step detector alive (motion samples arriving) and no step for `stationaryAfterMs`.
    public func isStationary(nowMs: Int64) -> Bool {
        guard let first = motionFirstMs, let lastMotion = motionLastMs,
              nowMs - lastMotion <= Self.motionAliveMs else { return false }
        let quietSince = max(lastStepMs ?? first, first)
        return nowMs - quietSince >= Self.stationaryAfterMs
    }

    /// The current own velocity, or nil when nothing honest can be said.
    public func estimate(nowMs: Int64) -> OwnVelocity? {
        // 0. Stationary: detector alive and quiet for stationaryAfterMs (since the last step or since it started).
        // Checked before GPS: Doppler speed lags a stop by about a second and a fix stays "fresh" for 2.5 s, while
        // the step detector sees the stop at once (this is a pedestrian estimator).
        if isStationary(nowMs: nowMs) {
            return OwnVelocity(eastMps: 0, northMps: 0, sigmaMps: Self.stationarySigmaMps,
                               source: .stationary, isStationary: true, tsMs: nowMs)
        }

        // 1. GPS Doppler velocity.
        if let g = lastGps, nowMs - g.tsMs <= Self.gpsMaxAgeMs, nowMs >= g.tsMs, Self.gpsUsable(g) {
            let courseAcc = max(g.courseAccuracyDeg, Self.gpsCourseAccuracyFloorDeg)
            let v = Self.vector(speed: g.speedMps, bearingDeg: g.courseDeg)
            return OwnVelocity(eastMps: v.east, northMps: v.north,
                               sigmaMps: Self.vectorSigma(speed: g.speedMps, speedSigma: g.speedAccuracyMps,
                                                          dirSigmaDeg: courseAcc),
                               source: .gps, isStationary: false, tsMs: nowMs)
        }

        // 2. PDR: recent steps with a measurable cadence.
        if let cadence = cadenceHz(nowMs: nowMs) {
            let stepLen = calibratedStepLengthM ?? Self.modelStepLengthM(cadenceHz: cadence)
            let relErr = calibratedStepLengthM == nil ? Self.stepLengthRelErrModel : Self.stepLengthRelErrCalibrated
            let speed = cadence * stepLen
            let speedSigma = (pow(speed * relErr, 2) + pow(Self.pdrSpeedFloorMps, 2)).squareRoot()
            if let h = lastHeading, nowMs - h.tsMs <= Self.headingMaxAgeMs, let hSigma = Self.headingSigmaDeg(h) {
                let v = Self.vector(speed: speed, bearingDeg: h.headingDeg)
                return OwnVelocity(eastMps: v.east, northMps: v.north,
                                   sigmaMps: Self.vectorSigma(speed: speed, speedSigma: speedSigma, dirSigmaDeg: hSigma),
                                   source: .pdr, isStationary: false, tsMs: nowMs)
            }
            // Walking, direction unknown: the zero vector, wrong by the whole speed (plus its own uncertainty).
            return OwnVelocity(eastMps: 0, northMps: 0,
                               sigmaMps: (speed * speed + speedSigma * speedSigma).squareRoot(),
                               source: .pdr, isStationary: false, tsMs: nowMs)
        }

        return nil
    }

    // MARK: LOG-v1 `velocity_sample` buckets (never coordinates, never a raw course)

    public static func speedBucket(_ mps: Double) -> String {
        switch mps {
        case ..<0.5: return "lt0.5"
        case ..<1.0: return "0.5-1"
        case ..<1.5: return "1-1.5"
        case ..<2.0: return "1.5-2"
        default: return "ge2"
        }
    }

    public static func headingAccuracyBucket(_ deg: Double?) -> String {
        guard let d = deg, d >= 0, d.isFinite else { return "invalid" }
        switch d {
        case ...10: return "le10"
        case ...20: return "le20"
        case ...45: return "le45"
        default: return "gt45"
        }
    }

    public static func sigmaBucket(_ mps: Double) -> String {
        switch mps {
        case ...0.25: return "le0.25"
        case ...0.5: return "le0.5"
        case ...1.0: return "le1"
        default: return "gt1"
        }
    }

    /// `velocity_sample.detail` as strings: `speed_b`, `source`, `hdg_acc_b`, `sigma_b`.
    public static func logBuckets(_ v: OwnVelocity, headingAccuracyDeg: Double?) -> [String: String] {
        [
            "speed_b": speedBucket(v.speedMps),
            "source": v.source.rawValue,
            "hdg_acc_b": headingAccuracyBucket(headingAccuracyDeg),
            "sigma_b": sigmaBucket(v.sigmaMps),
        ]
    }
}

/// Step detector on the vertical user acceleration (g, gravity removed): a low-passed signal must dip below
/// `lowG` (arm) and then rise above `highG` (fire) with at least `minIntervalMs` since the last step. One step per
/// vertical oscillation; deterministic.
public struct StepDetector: Equatable, Sendable {
    public static let highG = 0.10
    public static let lowG = -0.05
    /// ≥ 0.28 s between steps (≤ ~3.5 steps/s: running cadence upper bound).
    public static let minIntervalMs: Int64 = 280
    /// EMA weight of the newest sample (≈ 25–50 Hz input).
    public static let alpha = 0.35

    public private(set) var filtered: Double = 0
    public private(set) var armed = false
    public private(set) var lastStepMs: Int64?

    public init() {}

    /// Returns true when this sample completes a step.
    public mutating func feed(verticalAccelG a: Double, atMs t: Int64) -> Bool {
        guard a.isFinite else { return false }
        filtered += Self.alpha * (a - filtered)
        if filtered < Self.lowG { armed = true }
        guard armed, filtered > Self.highG else { return false }
        if let last = lastStepMs, t - last < Self.minIntervalMs { return false }
        armed = false
        lastStepMs = t
        return true
    }
}
