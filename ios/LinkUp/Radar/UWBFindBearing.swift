import Foundation

// MARK: - UWB-FIND-TOKEN: how a measured NI direction becomes an honest Find arrow

/// The bearing uncertainty of a Nearby Interaction direction, derived from the **OS's own vector** instead of
/// invented.
///
/// `NINearbyObject` gives a distance and (inside the field of view) a unit direction in the device frame. It gives
/// no angular error, and the direction is only usable through the pitch model in `UWBDirectionMath`: the phone's
/// pitch is *assumed* to be 45°, not measured. That assumption is the dominant error of the azimuth for a peer that
/// is not level with the phone, so the sigma below is the sensitivity of the azimuth to that assumption:
///
///     σ_azimuth = max |azimuth(pitch ± δ) - azimuth(pitch)|,  δ = pitchSigmaRadians
///
/// Consequences that matter for Find, and that the tests drive:
/// - a peer roughly level with the phone (`v ≈ 0`) barely moves: σ is small, so the ±σ wedge is narrow and the
///   arrow is allowed;
/// - a peer almost straight overhead/underneath rotates violently under the same pitch error — and when the
///   horizontal projection collapses inside the ±δ band the azimuth is undefined, so σ is reported as `90°` and
///   `FindCompass` refuses to draw an arrow (`wedgeDeg > maxWedgeDeg`). That is the honest answer: a phone cannot
///   tell you which way is "that way" about something above your head.
///
/// `minimumDegrees` is a floor, not a measurement: NI's angle resolution is finite even in the best geometry, and
/// claiming an arbitrarily thin wedge would be a lie in the opposite direction.
public enum UWBBearingSigma {
    /// The pitch model itself (`UWBDirectionMath.defaultPitchRadians` = 45° handheld).
    public static let pitchAssumptionRadians: Double = .pi / 4.0
    /// How wrong that assumption may be. 10° covers flat-on-table, handheld at 45° and held-up-vertical without
    /// swallowing the level case.
    public static let pitchSigmaRadians: Double = 10.0 * .pi / 180.0
    /// SI floor on the azimuth sigma: a wedge narrower than this is not evidence.
    public static let minimumDegrees: Double = 3.0
    /// Reported when the geometry makes the azimuth undefined inside the pitch band (peer overhead).
    public static let maximumDegrees: Double = 90.0
    /// The horizontal projection below which `UWBDirectionMath` already refuses to name an azimuth.
    public static let minHorizontalProjection: Double = 0.05

    /// Azimuth sigma in degrees for one device-frame direction; `nil` when the direction is not a finite vector.
    public static func degrees(
        from direction: SIMD3<Float>,
        devicePitchRadians: Double = pitchAssumptionRadians,
        pitchSigmaRadians: Double = pitchSigmaRadians
    ) -> Double? {
        let x = Double(direction.x)
        let y = Double(direction.y)
        let z = Double(direction.z)
        guard x.isFinite, y.isFinite, z.isFinite, devicePitchRadians.isFinite, pitchSigmaRadians.isFinite else {
            return nil
        }
        func azimuth(_ pitch: Double) -> Double? {
            let forward = cos(pitch) * y - sin(pitch) * z
            guard hypot(x, forward) >= minHorizontalProjection else { return nil }
            return atan2(x, forward)
        }
        guard let base = azimuth(devicePitchRadians) else { return maximumDegrees }
        var worst = 0.0
        for offset in [-pitchSigmaRadians, pitchSigmaRadians] {
            guard let tilted = azimuth(devicePitchRadians + offset) else { return maximumDegrees }
            worst = max(worst, abs(Self.signedDelta(tilted, base)))
        }
        let degrees = worst * 180.0 / .pi
        return min(maximumDegrees, max(minimumDegrees, degrees))
    }

    /// `to - from` folded into `(-π, π]`, so a sigma that crosses the ±180° seam is not reported as ~360°.
    static func signedDelta(_ to: Double, _ from: Double) -> Double {
        var delta = to - from
        let twoPi = 2 * Double.pi
        while delta > .pi { delta -= twoPi }
        while delta <= -Double.pi { delta += twoPi }
        return delta
    }
}

/// One live UWB fix for one friend, as the Find screen needs it.
public struct UWBFindFix: Equatable, Sendable {
    /// Absolute bearing from me to the friend, degrees from true north. `.nan` when no bearing may be claimed —
    /// a distance-only session, or a sample too old to point with (`ageSeconds`).
    public let bearingDeg: Double
    public let distanceM: Double
    /// Azimuth sigma (`±wedge` half-angle) in degrees, never below `UWBBearingSigma.minimumDegrees`.
    ///
    /// INTERNAL. It gates whether an arrow may be drawn (`FindCompass.maxWedgeDeg`) and it is printed on the DEBUG
    /// Find line; it is never user copy (human lead, 2026-12-14: "do not show the sigma in Find").
    public let bearingSigmaDeg: Double
    /// FIND-DISTANCE-TRUTH (task 727cf0a4): how old the NI sample behind this fix is, in seconds.
    ///
    /// The measured number stays on the Find screen with this age instead of disappearing after
    /// `PrecisionRanging.staleAfter` (2 s). The *bearing* is still refused once stale — an old angle pointed at a
    /// friend who may have moved is a lie — but a 2 s old distance is not a lie, it is a 2 s old measurement.
    public let ageSeconds: Double

    public init(bearingDeg: Double, distanceM: Double, bearingSigmaDeg: Double, ageSeconds: Double = 0) {
        self.bearingDeg = bearingDeg
        self.distanceM = distanceM
        self.bearingSigmaDeg = bearingSigmaDeg
        self.ageSeconds = ageSeconds
    }
}

/// The one place where a UWB fix is turned into the Find compass input, plus the two guards that keep UWB from
/// speaking for a friend it is not ranging.
public enum UWBFindFeed {
    /// `haloM` such that `FindCompass.wedgeDeg` (`atan(u / d)`) is exactly the bearing sigma: the ±σ wedge the
    /// lead approved in #9044 then means the same thing for UWB as it does for GPS.
    public static func haloMeters(distanceM: Double, bearingSigmaDeg: Double) -> Double {
        guard distanceM.isFinite, distanceM >= 0, bearingSigmaDeg.isFinite else { return 0 }
        let sigma = min(88.0, max(0.0, bearingSigmaDeg))
        return distanceM * tan(sigma * .pi / 180.0)
    }

    /// UWB may feed Find only when the fix belongs to the friend Find is open for **and** that friend is this
    /// phone's live NI peer. A UWB source for anybody else is never plotted (it belongs to the radar screen).
    public static func admits(fixFriendID: Data, activePeerID: Data?, findFriendID: Data?) -> Bool {
        guard let activePeerID, let findFriendID else { return false }
        return fixFriendID == activePeerID && fixFriendID == findFriendID
    }

    /// The Find compass input for one UWB fix. `nil` when the numbers cannot describe a point.
    ///
    /// Mirrors `Radar6.plotUWB` (same label, `precision: .precise`, distance-only on the centre marker when the OS
    /// measured no bearing) with two additions: the honest `haloM` above, so the ≤25° wedge rule gates a UWB arrow
    /// exactly as it gates a GPS one, and the measured number (`measuredText`) the lead ruled Find must show.
    ///
    /// Three things this function decides, all of them tested in `UWBFindDistanceParityTests`:
    ///
    /// 1. **`rssiOverride` is `false`.** That flag means "this distance came from Bluetooth RSSI"
    ///    (`DistanceProvenance.rssi`), and `FindCompass` reads it to refuse holding an arrow across a gap
    ///    (`UWBFindDistance.canHoldArrow`). A **measured** UWB row is not an RSSI estimate, and marking it as one used
    ///    to cost a real UWB fix its hold. Distance-only UWB is still `false`: the reason it cannot point is
    ///    `bearingKnown == false`, not the provenance.
    /// 2. **A stale sample keeps its distance and loses its bearing.** Nothing is blanked (`ageSeconds`) and nothing
    ///    is invented (`bearingKnown: false`).
    /// 3. **The measured copy carries metres only**, one decimal, no sigma (`UWBFindDistance.copy`).
    public static func plot(bearingDeg: Double, distanceM: Double, bearingSigmaDeg: Double,
                            ageSeconds: Double = 0,
                            staleAfter: Double = UWBFindDistance.staleAfterSeconds) -> FindCompass.PlotInput? {
        guard distanceM.isFinite, distanceM >= 0 else { return nil }
        let d = max(0.0, distanceM)
        let halo = haloMeters(distanceM: d, bearingSigmaDeg: bearingSigmaDeg)
        let label = "\(Int(d.rounded())) m"
        let stale = UWBFindDistance.isStale(ageSeconds: ageSeconds, staleAfter: staleAfter)
        let measured = UWBFindDistance.copy(d, ageSeconds: ageSeconds, staleAfter: staleAfter)
        let provenance = DistanceProvenance.uwb
        guard bearingDeg.isFinite, bearingSigmaDeg.isFinite, !stale else {
            // Distance-only (or stale) fix: a precise distance with no claimable direction, which never points (REQ-C).
            return FindCompass.PlotInput(kind: .point, bearingDeg: .nan, bearingKnown: false,
                                         distanceM: d, haloM: halo, label: label,
                                         rssiOverride: provenance.rssiOverride, trueDistanceM: d,
                                         measuredText: measured)
        }
        return FindCompass.PlotInput(kind: .point, bearingDeg: RadarDirectionMath.normalizeDegrees(bearingDeg),
                                     bearingKnown: true, distanceM: d, haloM: halo, label: label,
                                     rssiOverride: provenance.rssiOverride, trueDistanceM: d,
                                     measuredText: measured)
    }
}
