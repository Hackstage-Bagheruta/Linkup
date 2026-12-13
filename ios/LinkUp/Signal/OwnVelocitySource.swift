import CoreLocation
import CoreMotion
import Foundation

/// Live adapter for `OwnVelocityEstimator`: runs CMDeviceMotion (step detection) and CMPedometer (pace → step
/// length) ONLY while Find is open and the app is in the foreground; AppState starts/stops it from `startFind` /
/// `stopFind` and the background/foreground notifications. GPS fixes and compass headings are pushed in by
/// AppState from its existing CLLocationManager (no second location manager here). RAM only, nothing persisted.
@MainActor
final class OwnVelocitySource {
    /// Device-motion rate. 25 Hz is plenty for ≤ 3.5 steps/s and cheap on the main queue.
    static let motionHz = 25.0
    /// How often the estimate is republished.
    static let publishIntervalSec = 0.5

    /// Called on the main actor with the latest estimate (nil = no honest estimate right now).
    var onEstimate: ((OwnVelocity?) -> Void)?

    /// UWB-MEASURED-PITCH (31bc4253): called at the publish cadence (0.5 s) with the smoothed device gravity, or nil
    /// before the first usable sample. Its own cadence on purpose — CLLocationManager's heading callbacks fire when the
    /// heading CHANGES, so a user who only tilts the phone (no yaw) would otherwise leave the UWB azimuth projecting
    /// with a stale pitch, which is the very error this task removes.
    var onGravity: (((x: Double, y: Double, z: Double)?) -> Void)?

    /// FIELD-AUDIT (feat/field-permission-audit): wall-clock arrival time of the last CMDeviceMotion sample, or
    /// nil if none has ever arrived. This is the difference between "standing still" (0.00 m/s with samples
    /// flowing) and "Motion & Fitness never granted" (0.00 m/s with no samples at all) — two states that used to
    /// render identically and cost a field test. RAM only, read by `FieldReadinessView`.
    private(set) var lastMotionSampleAtMs: Int64?

    /// UWB-MEASURED-PITCH (31bc4253): the latest device-frame gravity (in g, pointing DOWN), exponentially smoothed,
    /// or nil before the first usable CMDeviceMotion sample / when Motion & Fitness is denied. Read by
    /// `RadarUWBCoordinator.deviceGravityProvider` so the Find azimuth projects with a MEASURED pitch instead of the
    /// 45° constant. It is derived from the samples that already drive step detection, so there is no second motion
    /// manager, no extra permission prompt and no extra battery: the only change is that the value stops being thrown
    /// away.
    private(set) var latestGravity: (x: Double, y: Double, z: Double)?
    /// First-order low-pass on gravity, one step per motion sample. At 25 Hz, `0.85` is a ~0.25 s time constant: fast
    /// enough to follow the user tilting the phone, slow enough that a step's vertical jolt does not swing the arrow.
    static let gravitySmoothing = 0.85

    private let motion = CMMotionManager()
    private let pedometer = CMPedometer()
    private var estimator = OwnVelocityEstimator()
    private var timer: Timer?
    private(set) var isRunning = false

    private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        estimator = OwnVelocityEstimator()
        latestGravity = nil
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 1 / Self.motionHz
            motion.startDeviceMotionUpdates(to: .main) { [weak self] dm, _ in
                guard let dm else { return }
                // `dm.timestamp` is uptime; the other inputs use wall time, so stamp on arrival.
                let at = Self.ms(Date())
                MainActor.assumeIsolated { self?.ingestDeviceMotion(dm, atMs: at) }
            }
        }
        if CMPedometer.isPaceAvailable() || CMPedometer.isCadenceAvailable() {
            pedometer.startUpdates(from: Date()) { [weak self] data, _ in
                guard let data else { return }
                let sample = OwnVelocityEstimator.PedometerSample(
                    tsMs: Self.ms(data.endDate),
                    paceSecPerM: data.currentPace?.doubleValue,
                    cadenceStepsPerSec: data.currentCadence?.doubleValue
                )
                Task { @MainActor in self?.ingestPedometer(sample) }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.publishIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        motion.stopDeviceMotionUpdates()
        pedometer.stopUpdates()
        timer?.invalidate()
        timer = nil
        estimator = OwnVelocityEstimator()
        onEstimate?(nil)
        onGravity?(nil)
    }

    /// AppState forwards every own CoreLocation fix while Find is open.
    func ingest(location: CLLocation) {
        guard isRunning else { return }
        estimator.ingest(gps: .init(
            tsMs: Self.ms(location.timestamp),
            speedMps: location.speed,
            courseDeg: location.course,
            speedAccuracyMps: location.speedAccuracy,
            courseAccuracyDeg: location.courseAccuracy
        ))
    }

    /// AppState forwards every raw compass sample (true north when available, else magnetic).
    func ingest(headingDeg: Double, isTrueNorth: Bool, accuracyDeg: Double, at: Date) {
        guard isRunning else { return }
        estimator.ingest(heading: .init(tsMs: Self.ms(at), headingDeg: headingDeg, isTrueNorth: isTrueNorth,
                                        accuracyDeg: accuracyDeg))
    }

    func currentEstimate(now: Date = Date()) -> OwnVelocity? {
        guard isRunning else { return nil }
        return estimator.estimate(nowMs: Self.ms(now))
    }

    /// PDR travel since `start()`, metres (see `OwnVelocityEstimator.travelM`). `start()` builds a new estimator, so
    /// every Find session measures its own walk and 0 is the only answer outside Find. This is the distance the
    /// Find guidance's WALKING floor and the bearing latch's travel budget are measured against — the same step
    /// detector that feeds the estimator's speed, so the two cannot drift apart.
    var travelM: Double { isRunning ? estimator.travelM : 0 }

    private func ingestDeviceMotion(_ dm: CMDeviceMotion, atMs t: Int64) {
        guard isRunning else { return }
        // FIELD-AUDIT: record arrival before the usefulness gate below — a sample that is too quiet to use still
        // proves the sensors are delivering, which is the question the panel answers.
        lastMotionSampleAtMs = t
        // User acceleration projected on gravity; gravity points down, so negate for "up positive".
        let g = dm.gravity
        let norm = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
        guard norm > 0.1 else { return }
        // UWB-MEASURED-PITCH: keep the smoothed gravity. `g` is already in g units with |g| ≈ 1, and `norm > 0.1` has
        // rejected the degenerate samples, so this cannot publish a NaN or a zero vector.
        let alpha = Self.gravitySmoothing
        if let prior = latestGravity {
            latestGravity = (
                x: alpha * prior.x + (1 - alpha) * g.x,
                y: alpha * prior.y + (1 - alpha) * g.y,
                z: alpha * prior.z + (1 - alpha) * g.z
            )
        } else {
            latestGravity = (x: g.x, y: g.y, z: g.z)
        }
        let u = dm.userAcceleration
        let vertical = -(u.x * g.x + u.y * g.y + u.z * g.z) / norm
        estimator.ingest(verticalAccelG: vertical, atMs: t)
    }

    private func ingestPedometer(_ s: OwnVelocityEstimator.PedometerSample) {
        guard isRunning else { return }
        estimator.ingest(pedometer: s)
    }

    private func publish() {
        guard isRunning else { return }
        onEstimate?(currentEstimate())
        onGravity?(latestGravity)
    }
}
