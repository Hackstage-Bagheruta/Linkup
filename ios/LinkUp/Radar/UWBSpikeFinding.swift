import Foundation

/// IOS-UWB-SPIKE (task 89220f17): the two decisions that keep a two-phone UWB test honest, in a form
/// that can be tested with no radio at all.
///
/// # 1. May a session run, and may it ever show a direction?
///
/// `docs/spec/UWB-FINDING.md` §4.2 asks for the gate to be fixed and to **ask the peer, not only
/// yourself**: Apple's own sample reads the *received token's* capabilities
/// (`applesample@5b06896:NIJetpack/NISessionManager.swift:198-201`,
/// `token.deviceCapabilities.supportsExtendedDistanceMeasurement`) and refuses a session it cannot run
/// rather than running it degraded. `uwb-repos-ios.md` §7.1 V4 is the same rule.
///
/// Two distinct questions, and conflating them is the §4.2 defect:
/// - **Distance** needs `supportsPreciseDistanceMeasurement` on both ends. Without it there is no session.
/// - **Direction** needs `supportsDirectionMeasurement` on both ends. Without it the session still runs —
///   a distance is a good outcome — but no arrow may ever be drawn, and the UI must say
///   "direction unknown" (`UWB-FINDING` REQ-C), never degrade silently.
///
/// Apple's shipped sample never asks the second question (`supportsDirectionMeasurement` appears nowhere
/// in it, §1.5), which is why the mined reference cannot tell "distance only" from "arrow-capable".
///
/// # 2. Camera assistance is a decision, not a flag
///
/// `uwb-repos-ios.md` §7.1 V14 / §7.3 D14: Apple's sample sets `isCameraAssistanceEnabled = true`
/// unconditionally (`NISessionManager.swift:187`), which costs the camera, ARKit convergence and two
/// permissions on every session for a bearing a U1 measures for free. `docs/SPEC.md` Appendix R Q2 keeps
/// camera assistance **OFF for v1** (`UWB-FINDING` §2.1 caveat 1), and `dustedrob`'s
/// `MultiplatformUwbManager.kt:42-50` supplies the third option: off when the radio measures direction,
/// off when the mode is disabled, else on iff the hardware supports it. This type encodes all three
/// inputs so a test can pin each branch; the spike passes `v1RulingAllowsCamera: false`.
public struct UWBPeerCapabilities: Equatable, Sendable {
    /// `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement` (local) or the same property on
    /// the *peer's* received `NIDiscoveryToken` (remote).
    public var supportsPreciseDistance: Bool
    /// `…supportsDirectionMeasurement`. The only thing that may ever unlock an arrow.
    public var supportsDirection: Bool
    /// `…supportsExtendedDistanceMeasurement` (iOS 17+, extended distance measurement).
    public var supportsExtendedDistance: Bool

    public init(supportsPreciseDistance: Bool = false,
                supportsDirection: Bool = false,
                supportsExtendedDistance: Bool = false) {
        self.supportsPreciseDistance = supportsPreciseDistance
        self.supportsDirection = supportsDirection
        self.supportsExtendedDistance = supportsExtendedDistance
    }
}

public enum UWBSessionGate {
    public enum Refusal: String, Equatable, Sendable {
        /// This phone cannot measure precise distance: no session, and nothing to display.
        case localNoPreciseDistance = "local_no_precise_distance"
        /// The peer's token says *it* cannot measure precise distance: refusing beats running degraded.
        case peerNoPreciseDistance = "peer_no_precise_distance"
        /// The pasted/scanned code was this phone's own token.
        case peerIsSelf = "peer_is_self"
    }

    public enum Decision: Equatable, Sendable {
        /// Run the session. `directionExpected` is a *prediction* from both capability reports, not a
        /// measurement: on a session without camera assistance a U2-or-later phone may still deliver no
        /// `direction` (`UWB-FINDING` §2.1 row 1), and the UI waits for a real sample either way.
        case run(directionExpected: Bool)
        case refuse(Refusal)
    }

    public static func decide(local: UWBPeerCapabilities, peer: UWBPeerCapabilities) -> Decision {
        guard local.supportsPreciseDistance else { return .refuse(.localNoPreciseDistance) }
        guard peer.supportsPreciseDistance else { return .refuse(.peerNoPreciseDistance) }
        return .run(directionExpected: local.supportsDirection && peer.supportsDirection)
    }

    /// V14, with the v1 ruling as an explicit input rather than a hidden constant.
    public static func cameraAssistanceEnabled(directionMeasured: Bool,
                                               hardwareSupportsCamera: Bool,
                                               v1RulingAllowsCamera: Bool) -> Bool {
        if directionMeasured { return false }
        guard v1RulingAllowsCamera else { return false }
        return hardwareSupportsCamera
    }
}

/// What the spike screen is allowed to show, as data. Nothing here draws anything.
///
/// The rule (`UWB-FINDING` REQ-C): a distance without a bearing is a good outcome; a distance presented
/// as if it came with a direction is the defect. So `arrowDeg` is non-`nil` **only** when a measured
/// direction arrived, is finite, and is fresh, and every other case carries a non-`ok` `reason` and the
/// shipped "direction unknown" marker (`UWB-FINDING` §6.5).
public struct UWBSpikeReading: Equatable, Sendable {
    /// Contract spellings borrowed from FIND-COMPASS (`arrow` · `look_around` · `no_data`).
    public enum Mode: String, Equatable, Sendable {
        case arrow
        case lookAround = "look_around"
        case noData = "no_data"
    }

    /// `FINDING_REASON` spellings from `UWB-FINDING` §6.5, restricted to the ones this spike can produce.
    public enum Reason: String, Equatable, Sendable {
        case ok
        case uwbDirectionMissing = "uwb_direction_missing"
        case directionStale = "direction_stale"
        case uwbDistanceUnavailable = "uwb_distance_unavailable"
        case rangingRefused = "ranging_refused"
    }

    public var mode: Mode
    public var reason: Reason
    /// FIND-COMPASS F3-shaped text: never two decimals (see `UWB-FINDING` §6.6 rule 1), and every
    /// distance-only case carries the `· direction unknown` marker.
    public var label: String
    /// Degrees clockwise from straight ahead, `[0, 360)`; non-`nil` iff `mode == .arrow`.
    public var arrowDeg: Double?
    public var distanceMeters: Float?

    public init(mode: Mode, reason: Reason, label: String, arrowDeg: Double?, distanceMeters: Float?) {
        self.mode = mode
        self.reason = reason
        self.label = label
        self.arrowDeg = arrowDeg
        self.distanceMeters = distanceMeters
    }
}

public enum UWBSpikeFinding {
    /// FIND-COMPASS `arrowExitSec`: a held angle is allowed for 5 s, then the arrow must go.
    public static let directionHoldSec: Double = 5
    /// `UWB-FINDING` §6.5: the shipped direction-unknown marker for a distance without a bearing.
    public static let directionUnknownSuffix = " · direction unknown"
    /// Under a metre a UWB range says nothing worth printing.
    public static let closestLabel = "Close by"
    public static let closestMeters: Float = 1

    public static func label(distanceMeters: Float?) -> String {
        guard let meters = distanceMeters, meters.isFinite, meters >= 0 else { return "Nearby, no direction" }
        if meters < closestMeters { return closestLabel }
        return "~" + String(format: "%.1f", Double(meters)) + " m"
    }

    /// Exhaustive over the three modes — the UI must not invent a fourth
    /// (`UWB-FINDING` §6.5: FIND-COMPASS's contract is consumed, not extended).
    ///
    /// - `distanceMeters`: the last NI `distance`, or `nil` when the OS gave none.
    /// - `relativeAzimuthDeg`: the peer's bearing relative to straight ahead, **already measured by the
    ///   OS** (`UWBDirectionMath.relativeAzimuthDegrees`, or `horizontalAngle` on a camera-assisted
    ///   session). Passing `nil` here is the honest way to say "no direction"; nothing is inferred from
    ///   `distanceMeters`.
    /// - `azimuthSampledAt`/`now`: the 5 s hold, in `ProcessInfo.systemUptime` seconds.
    public static func declare(distanceMeters: Float?,
                              relativeAzimuthDeg: Double?,
                              azimuthSampledAt: Double?,
                              now: Double) -> UWBSpikeReading {
        let label = label(distanceMeters: distanceMeters)
        guard let meters = distanceMeters, meters.isFinite, meters >= 0 else {
            return UWBSpikeReading(mode: .noData, reason: .uwbDistanceUnavailable,
                                   label: label, arrowDeg: nil, distanceMeters: nil)
        }

        let age: Double? = {
            guard let sampledAt = azimuthSampledAt else { return nil }
            let delta = now - sampledAt
            return delta.isFinite ? delta : nil
        }()

        guard let azimuth = relativeAzimuthDeg, azimuth.isFinite else {
            return UWBSpikeReading(mode: .lookAround, reason: .uwbDirectionMissing,
                                   label: label + directionUnknownSuffix, arrowDeg: nil,
                                   distanceMeters: meters)
        }
        guard let age, age >= -directionHoldSec, age <= directionHoldSec else {
            return UWBSpikeReading(mode: .lookAround, reason: .directionStale,
                                   label: label + directionUnknownSuffix, arrowDeg: nil,
                                   distanceMeters: meters)
        }
        return UWBSpikeReading(mode: .arrow, reason: .ok, label: label,
                               arrowDeg: normalizeDegrees(azimuth), distanceMeters: meters)
    }

    /// The gate refused: there is nothing measured, so there is no label to attach to and no arrow.
    public static func refused(_ refusal: UWBSessionGate.Refusal) -> UWBSpikeReading {
        UWBSpikeReading(mode: .lookAround, reason: .rangingRefused,
                        label: "UWB not available with this peer (\(refusal.rawValue))",
                        arrowDeg: nil, distanceMeters: nil)
    }

    static func normalizeDegrees(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        let remainder = degrees.truncatingRemainder(dividingBy: 360)
        let positive = remainder < 0 ? remainder + 360 : remainder
        return positive >= 360 || positive == 0 ? 0 : positive
    }
}
