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
/// Converts Nearby Interaction's device-local 3D unit vector (`NINearbyObject.direction`) into an honest horizontal
/// azimuth and world bearing for `RadarDirectionSource.uwb`.
///
/// Nearby Interaction device coordinate frame (portrait, screen facing user):
/// - `+x`: right edge of the phone (+90° clockwise from forward)
/// - `+y`: top edge of the phone (forward when lying flat on a table)
/// - `-z`: out the back camera (forward when held vertically upright)
///
/// The projection is `cos(pitch) * y - sin(pitch) * z`, which handles flat-on-table (`z ~ 0`), handheld at 45°
/// (`y ~ -z`) and vertical (`y ~ 0`) without degenerating. When the horizontal projection magnitude is `< 0.05` (peer
/// along the phone's own axis), direction is reported as unknown (`nil`) rather than inventing a bearing.
///
/// UWB-MEASURED-PITCH (31bc4253): this file is Foundation-only, so the projection is compiled and exercised by
/// `tools/ios/uwb_spike_pure_tests.sh`. The pitch constant here is only the FALLBACK; the live path passes a
/// `UWBDeviceAttitude` measured from gravity (see below), which removes the pitch term instead of pricing it.
public enum UWBDirectionMath {
    /// Default device pitch from horizontal (45° handheld viewing angle). Since 31bc4253 this is the fallback used when
    /// no attitude sample exists, not the value the live path projects with.
    public static let defaultPitchRadians: Double = .pi / 4.0
    /// Minimum horizontal projection magnitude to trust an azimuth (prevents noise directly overhead).
    public static let minHorizontalProjection: Double = 0.05

    /// Relative clockwise azimuth in `[0, 360)` where `0°` = straight ahead, `90°` = right, `180°` = behind,
    /// `270°` = left. Returns `nil` when direction is non-finite or degenerate.
    public static func relativeAzimuthDegrees(
        from direction: SIMD3<Float>,
        devicePitchRadians: Double = defaultPitchRadians
    ) -> Double? {
        // One projection implementation (`UWBFindAzimuth`), so the measured and assumed paths cannot drift apart; this
        // scalar entry point is kept for call sites and tests that pass a pitch explicitly.
        UWBFindAzimuth.relativeDegrees(from: direction, attitude: .assumed(pitchRadians: devicePitchRadians))
    }
}

/// Where the azimuth's pitch comes from — the one thing that decides whether the Find arrow points at the friend.
///
/// Measured error budget (`tools/ranging/bearing_error_budget.mjs`, 7bac333, reproduced in
/// `docs/spec/`-adjacent report UWB-MEASURED-PITCH): the hardcoded 45° pitch is the DOMINANT bearing error for a peer
/// that is not level with the phone — median 26.9° at 1 m, 14.2° at 2 m, 5.8° at 5 m — and below ~1.5 m it can
/// SIGN-FLIP, so the arrow points behind the user while the distance stays perfect. The heading is provably not the
/// culprit (it cancels: `worldBearing = heading + azimuth`, `arrow = worldBearing - heading`), which leaves the pitch.
///
/// So the pitch is measured from gravity instead of assumed. The mapping is exact, not a fit: with the device frame
/// `x` right, `y` up the screen, `z` out of the screen toward the viewer, and a phone tilted back by `p` from flat,
/// the device axes are `y = cos p · F + sin p · U` and `z = -sin p · F + cos p · U`, so gravity (down, i.e. `-U`) in
/// device coordinates is
///
///     g = (0, -sin p, -cos p)          ⇒     p = atan2(-g.y, -g.z)
///
/// which is the inverse of the very model `relativeAzimuthDegrees` applies. Feeding `p` back in therefore does not
/// change the geometry — it stops guessing at its only free parameter.
public enum UWBDeviceAttitude: Equatable, Sendable {
    /// A real attitude sample. `gravity` is CoreMotion's device-frame gravity, in g, pointing DOWN.
    case measured(gravity: SIMD3<Double>)
    /// The historical constant: no Motion & Fitness permission, no motion sample yet, or a non-finite vector.
    /// `pitchRadians` is 45° unless a caller passes the old explicit pitch.
    case assumed(pitchRadians: Double)

    /// What every path degrades to: the 45° handheld assumption, unchanged from before this fix.
    public static let defaultAssumed = UWBDeviceAttitude.assumed(pitchRadians: UWBBearingSigma.pitchAssumptionRadians)

    /// Plausible `|gravity|` band. CoreMotion reports ~1.0 g; anything outside this is not an attitude sample.
    public static let gravityMagnitudeBand: ClosedRange<Double> = 0.5...1.5

    /// `.measured` when the vector is real, `.assumed` otherwise — never a third state, never a NaN pitch.
    public static func fromGravity(_ gravity: SIMD3<Double>?) -> UWBDeviceAttitude {
        guard let g = gravity,
              g.x.isFinite, g.y.isFinite, g.z.isFinite else { return .defaultAssumed }
        let norm = (g.x * g.x + g.y * g.y + g.z * g.z).squareRoot()
        guard gravityMagnitudeBand.contains(norm) else { return .defaultAssumed }
        return .measured(gravity: g / norm)
    }

    /// Convenience for the CoreMotion adapter's `(x, y, z)` tuple, keeping CoreMotion types out of this file so it
    /// still compiles on Linux.
    public static func fromGravity(x: Double?, y: Double?, z: Double?) -> UWBDeviceAttitude {
        guard let x, let y, let z else { return .defaultAssumed }
        return fromGravity(SIMD3<Double>(x, y, z))
    }

    public var isMeasured: Bool {
        if case .measured = self { return true }
        return false
    }

    /// The pitch the azimuth is projected with. Measured: `atan2(-g.y, -g.z)`; assumed: the constant.
    public var pitchRadians: Double {
        switch self {
        case .assumed(let pitch):
            return pitch.isFinite ? pitch : UWBDeviceAttitude.defaultPitchRadians
        case .measured(let g):
            return atan2(-g.y, -g.z)
        }
    }

    /// `pitch` of the historical constant, restated here so this file does not reach into the coordinator.
    public static var defaultPitchRadians: Double { UWBBearingSigma.pitchAssumptionRadians }

    /// How wrong the pitch may still be. A measured attitude is a measurement with a small residual (CoreMotion
    /// gravity is good to about a degree; a walking phone's gravity estimate wobbles a little more, and the app
    /// smooths it), so this is the ONLY number that should shrink — the geometry sweep in `UWBBearingSigma` is
    /// unchanged.
    public var pitchSigmaRadians: Double {
        isMeasured ? UWBDeviceAttitude.measuredResidualSigmaRadians : UWBBearingSigma.pitchSigmaRadians
    }

    /// Residual pitch uncertainty of a measured attitude. An ASSUMPTION about hardware, not a measurement of it:
    /// 2° is 5x tighter than the 10° constant and is verified on a device only by the debug line in Find. If a field
    /// walk shows the arrow still swinging with tilt, this is the number to raise before distrusting the fix.
    public static let measuredResidualSigmaRadians: Double = 2.0 * .pi / 180.0

    /// `measured 37 deg` / `assumed 45 deg` — what the Find path line prints after the word `pitch`.
    public var debugValue: String {
        let degrees = UWBDeviceAttitude.degreesText(pitchRadians)
        return isMeasured ? "measured \(degrees)" : "assumed \(degrees)"
    }

    /// `pitch measured 37 deg` / `pitch assumed 45 deg`, for logs and standalone diagnostics.
    public var debugLabel: String { "pitch \(debugValue)" }

    /// Whole degrees, `-0` folded to `0` and the `-180` seam folded to `180`, so the debug line is stable across ticks
    /// (an upside-down phone is `180`, never `-180`, and a flat one is `0`, never `-0`).
    static func degreesText(_ radians: Double) -> String {
        guard radians.isFinite else { return "0 deg" }
        var degrees = (radians * 180.0 / .pi).rounded()
        if degrees > 180 { degrees -= 360 }
        if degrees <= -180 { degrees += 360 }
        return "\(Int(degrees == 0 ? 0 : degrees)) deg"
    }
}

/// The azimuth projection, in the one place both the coordinator and the tests use it.
///
/// `.assumed` keeps the shipped scalar formula bit-for-bit (`forward = cos(p)·y - sin(p)·z`, `right = x`), so nothing
/// about today's behaviour changes when there is no attitude sample. `.measured` does the same projection with the
/// real up axis instead of the assumed one:
///
///     aim   a = (0, cos p, -sin p)        — horizontal by construction when p is measured (`a · g = 0`)
///     right r = a × up,  up = -g          — so roll is handled too, not only pitch
///     azimuth = atan2(d · r, d · a)
///
/// When `g` is the ideal `(0, -sin p, -cos p)` this reduces to the scalar formula to 1e-9, which is what
/// `RadarUWBPitchTests` pins: the measured path is a strict generalisation, not a second model.
public enum UWBFindAzimuth {
    /// The horizontal projection below which the azimuth is undefined (peer along the phone's own axis).
    public static let minHorizontalProjection: Double = UWBBearingSigma.minHorizontalProjection

    /// Relative clockwise azimuth in `[0, 360)`, `nil` when the direction or the attitude cannot define one.
    public static func relativeDegrees(from direction: SIMD3<Float>, attitude: UWBDeviceAttitude) -> Double? {
        let d = SIMD3<Double>(Double(direction.x), Double(direction.y), Double(direction.z))
        guard d.x.isFinite, d.y.isFinite, d.z.isFinite else { return nil }
        let pitch = attitude.pitchRadians
        guard pitch.isFinite else { return nil }

        let cosP = cos(pitch)
        let sinP = sin(pitch)

        switch attitude {
        case .assumed:
            let forward = cosP * d.y - sinP * d.z
            guard hypot(d.x, forward) >= minHorizontalProjection else { return nil }
            return RadarDirectionMath.normalizeDegrees(atan2(d.x, forward) * 180.0 / .pi)
        case .measured(let gravity):
            // Gravity is validated at construction, but a hand-built `.measured` may still be junk: refuse rather
            // than project against a NaN axis and hand back a confident bearing.
            guard gravity.x.isFinite, gravity.y.isFinite, gravity.z.isFinite else { return nil }
            let norm = (gravity.x * gravity.x + gravity.y * gravity.y + gravity.z * gravity.z).squareRoot()
            guard norm > 0, norm.isFinite else { return nil }
            let up = -gravity / norm
            let aim = SIMD3<Double>(0, cosP, -sinP)
            let right = cross(aim, up)
            let rightNorm = (right.x * right.x + right.y * right.y + right.z * right.z).squareRoot()
            // `aim · up == 0` is what makes `right` a unit vector; if roll/pitch disagree the frame is degenerate.
            guard rightNorm >= minHorizontalProjection, rightNorm.isFinite else { return nil }
            let rightUnit = right / rightNorm
            let horizontalAim = cross(up, rightUnit)   // reproduces `aim`, re-orthogonalised against `up`
            let r = dot(d, rightUnit)
            let f = dot(d, horizontalAim)
            guard hypot(r, f) >= minHorizontalProjection else { return nil }
            return RadarDirectionMath.normalizeDegrees(atan2(r, f) * 180.0 / .pi)
        }
    }

    static func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        a.x * b.x + a.y * b.y + a.z * b.z
    }

    static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3<Double>(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }
}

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

    /// The same sweep, with the pitch AND its uncertainty taken from the attitude. A measured attitude collapses the
    /// sigma to the geometry term (plus its small residual); the 45° assumption keeps the 10° band it always had.
    /// Degeneracy is unchanged: a peer along the phone's own axis still reports `maximumDegrees`, so Find still refuses
    /// to draw an arrow, whatever the pitch source.
    public static func degrees(
        from direction: SIMD3<Float>,
        attitude: UWBDeviceAttitude
    ) -> Double? {
        degrees(
            from: direction,
            devicePitchRadians: attitude.pitchRadians,
            pitchSigmaRadians: attitude.pitchSigmaRadians
        )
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
    /// FIND-DIRECTION-UI-TRUTH (task b38e79f6): how old the **bearing** is, in seconds — which is not the same
    /// number as `ageSeconds` once the angle was recovered by our own solver.
    ///
    /// `ageSeconds` is the age of the last Nearby Interaction *sample*: on an iPhone whose
    /// `NINearbyObject.direction` is nil (15 Pro / 15 Pro Max, `uwb_caps direction=false`) the samples arrive at
    /// ~10 Hz forever while the *angle* was solved once, seconds ago, and is only being HELD by `BearingLatch`. A
    /// screen that prints the sample age for a solved angle claims a freshness it does not have.
    ///
    /// `nil` = unknown → the sample age stands in (the pre-fix behaviour, and the correct one for a measured angle).
    public let bearingAgeSeconds: Double?
    /// Which of the three arrows this is (`FindArrowTruth.Origin`). Internal, DEBUG-line only: never user copy.
    public let bearingOrigin: FindArrowTruth.Origin

    public init(
        bearingDeg: Double,
        distanceM: Double,
        bearingSigmaDeg: Double,
        ageSeconds: Double = 0,
        bearingAgeSeconds: Double? = nil,
        bearingOrigin: FindArrowTruth.Origin = .measured
    ) {
        self.bearingDeg = bearingDeg
        self.distanceM = distanceM
        self.bearingSigmaDeg = bearingSigmaDeg
        self.ageSeconds = ageSeconds
        self.bearingAgeSeconds = bearingAgeSeconds
        self.bearingOrigin = bearingOrigin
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
                            bearingAgeSeconds: Double? = nil,
                            staleAfter: Double = UWBFindDistance.staleAfterSeconds) -> FindCompass.PlotInput? {
        guard distanceM.isFinite, distanceM >= 0 else { return nil }
        let d = max(0.0, distanceM)
        let halo = haloMeters(distanceM: d, bearingSigmaDeg: bearingSigmaDeg)
        let label = "\(Int(d.rounded())) m"
        let stale = UWBFindDistance.isStale(ageSeconds: ageSeconds, staleAfter: staleAfter)
        // FIND-DIRECTION-UI-TRUTH (task b38e79f6): two clocks, not one. The DISTANCE is stale when the last sample
        // is old (`staleAfter`); the ANGLE is stale when the solve behind it is old (`FindArrowTruth
        // .solvedHoldMaxAgeSec`), which is a different and longer question — a held solve is deliberately carried
        // through refusals. A held angle that outlives that window is a frozen arrow pointing at where the friend
        // was, and it is withdrawn here rather than drawn with a confident needle.
        let bearingStale = UWBFindDistance.isStale(
            ageSeconds: bearingAgeSeconds ?? ageSeconds,
            staleAfter: FindArrowTruth.solvedHoldMaxAgeSec
        )
        let measured = UWBFindDistance.copy(d, ageSeconds: ageSeconds, staleAfter: staleAfter)
        let provenance = DistanceProvenance.uwb
        guard bearingDeg.isFinite, bearingSigmaDeg.isFinite, !stale, !bearingStale else {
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

    /// Which of the three plots the Find screen draws — the DIRECTION question, which is not the distance question.
    ///
    /// `UWBFindSource.preferred` answers "which source do I take the number from" and its answer is `UWB > GPS >
    /// RSSI`, frozen by `UWBFindDistanceParityTests`. That rule was written when a UWB row always carried an angle.
    /// On the phones this task is about it does not: `direction=nil` makes `bearingFix` return a **distance-only**
    /// `UWBFindFix`, whose `PlotInput.bearingKnown` is false, and `preferred(uwb: true, …)` picks it anyway — so the
    /// Find screen says *Direction unknown here* while the very same friend's radar plot
    /// (`RadarUWBCoordinator.latchedOr` → `radarDirectionSources` → `Radar6.Plot`) carries a solved bearing measured
    /// from that same radio. The number is right, the arrow is missing, and the screen cannot tell the user which.
    ///
    /// So: a source that CAN point beats a source that cannot, and among sources that can point the frozen order
    /// still decides. When the chosen plot is the GPS/fused one but a UWB row exists, the measured copy
    /// (`FIND-DISTANCE-TRUTH`, the lead's `~2.3 m`) is carried across: it is the same physical distance from the same
    /// radio, and dropping it would trade one lie for another.
    public static func choose(
        uwb: FindCompass.PlotInput?,
        gps: FindCompass.PlotInput?,
        rssi: FindCompass.PlotInput?
    ) -> FindCompass.PlotInput? {
        func points(_ plot: FindCompass.PlotInput?) -> Bool {
            guard let plot, plot.kind == .point, plot.bearingKnown, plot.bearingDeg.isFinite else { return false }
            return true
        }
        if points(uwb) { return uwb }
        if points(gps) {
            guard var chosen = gps else { return gps }
            if chosen.measuredText == nil { chosen.measuredText = uwb?.measuredText }
            return chosen
        }
        // Nothing can point: the frozen distance order decides, so the screen still shows the best number.
        if let uwb { return uwb }
        if let gps { return gps }
        return rssi
    }
}
