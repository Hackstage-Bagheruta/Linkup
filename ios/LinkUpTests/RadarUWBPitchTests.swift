import XCTest
@testable import LinkUp

/// UWB-MEASURED-PITCH (31bc4253): the pitch stops being a 45° guess.
///
/// The arithmetic behind these tests is `tools/ranging/bearing_error_budget.mjs --row pitch_projection` (measure branch
/// 7bac333, merged into this branch): the constant pitch is the dominant bearing error for a peer that is not level
/// with the phone — median 26.9° at 1 m, 14.2° at 2 m, 5.8° at 5 m, and a SIGN FLIP below ~1.5 m — while the heading
/// provably cancels. So the pitch is measured from CoreMotion gravity instead.
///
/// What is exercised here is the real product code (`UWBDeviceAttitude`, `UWBFindAzimuth`, `UWBBearingSigma`), not a
/// copy. What is NOT exercised: CoreMotion itself, the coordinator's plumbing (`RadarUWBCoordinator.swift` needs
/// CoreMotion-importing neighbours, so it is `swiftc -parse`d only) and the SwiftUI debug line's rendering.
final class RadarUWBPitchTests: XCTestCase {

    private let degreesPerRadian = 180.0 / Double.pi

    // MARK: - Geometry, transcribed from tools/ranging/bearing_error_budget.mjs

    /// Device-frame gravity (in g, pointing DOWN) of a phone held at `pitchDeg` back from flat. This is the inverse of
    /// the projection the app applies: `g = (0, -sin p, -cos p)`.
    private func idealGravity(pitchDeg: Double) -> SIMD3<Double> {
        let p = pitchDeg / degreesPerRadian
        return SIMD3<Double>(0, -sin(p), -cos(p))
    }

    /// The NI device-frame direction of a peer at horizontal `azimuthDeg` (0 = straight ahead) and `elevationDeg`, seen
    /// by a phone held at `pitchDeg`. Same construction as `deviceDirection` in the JS error-budget harness, so a
    /// number here can be compared with a row there.
    private func deviceDirection(azimuthDeg: Double, elevationDeg: Double, pitchDeg: Double) -> SIMD3<Float> {
        let a = azimuthDeg / degreesPerRadian
        let e = elevationDeg / degreesPerRadian
        let p = pitchDeg / degreesPerRadian
        return SIMD3<Float>(
            Float(cos(e) * sin(a)),
            Float(cos(e) * cos(a) * cos(p) + sin(e) * sin(p)),
            Float(-cos(e) * cos(a) * sin(p) + sin(e) * cos(p))
        )
    }

    /// Fold into `(-180, 180]` so a difference across the seam is not read as ~360°.
    private func delta(_ a: Double, _ b: Double) -> Double {
        var d = a - b
        while d > 180 { d -= 360 }
        while d <= -180 { d += 360 }
        return d
    }

    // MARK: - (a) a measured pitch yields the true azimuth at every hold

    func testMeasuredPitchRecoversTheTrueAzimuthAtEveryHold() {
        for pitchDeg in [0.0, 20.0, 45.0, 70.0, 90.0] {
            let gravity = idealGravity(pitchDeg: pitchDeg)
            let attitude = UWBDeviceAttitude.fromGravity(gravity)
            XCTAssertTrue(attitude.isMeasured, "a real gravity vector must be used as measured")
            XCTAssertEqual(attitude.pitchRadians * degreesPerRadian, pitchDeg, accuracy: 1e-6,
                           "the recovered pitch must be the pitch we built the vector for")

            for elevationDeg in [0.0, 20.0, 50.0] {
                for azimuthDeg in [0.0, 20.0, 45.0, 90.0, 180.0, 300.0] {
                    let direction = deviceDirection(azimuthDeg: azimuthDeg, elevationDeg: elevationDeg, pitchDeg: pitchDeg)
                    guard let measured = UWBFindAzimuth.relativeDegrees(from: direction, attitude: attitude) else {
                        return XCTFail("pitch \(pitchDeg) elevation \(elevationDeg) azimuth \(azimuthDeg): no azimuth")
                    }
                    // 1e-4 deg, not 1e-9: `NINearbyObject.direction` arrives as Float32, so the direction fed in is
                    // already rounded to ~6e-8 per component and the recovered azimuth inherits ~2e-6 deg. Anything
                    // above that would be a model error; the tolerance sits an order of magnitude above the input's
                    // own quantisation and nothing more.
                    XCTAssertEqual(delta(measured, azimuthDeg), 0, accuracy: 1e-4,
                                   "pitch \(pitchDeg) elevation \(elevationDeg) azimuth \(azimuthDeg) -> \(measured)")
                }
            }
        }
    }

    /// The measured path is a strict generalisation, not a second model: with ideal gravity it must agree with the
    /// shipped scalar formula to the last bit that matters.
    func testMeasuredPathReducesToTheShippedScalarFormula() {
        for pitchDeg in [0.0, 20.0, 45.0, 70.0, 90.0] {
            let attitude = UWBDeviceAttitude.fromGravity(idealGravity(pitchDeg: pitchDeg))
            for azimuthDeg in [0.0, 10.0, 45.0, 90.0, 170.0, 250.0] {
                for elevationDeg in [0.0, 30.0] {
                    let direction = deviceDirection(azimuthDeg: azimuthDeg, elevationDeg: elevationDeg, pitchDeg: pitchDeg)
                    let scalar = UWBDirectionMath.relativeAzimuthDegrees(
                        from: direction,
                        devicePitchRadians: pitchDeg / degreesPerRadian
                    )
                    let measured = UWBFindAzimuth.relativeDegrees(from: direction, attitude: attitude)
                    guard let scalar, let measured else {
                        return XCTFail("pitch \(pitchDeg) azimuth \(azimuthDeg): both paths must produce an azimuth")
                    }
                    XCTAssertEqual(delta(measured, scalar), 0, accuracy: 1e-9,
                                   "the measured projection must reduce to the shipped one at the true pitch")
                }
            }
        }
    }

    // MARK: - RED PROOF, as a number: the constant is wrong exactly where the field report says

    /// The defect this task exists to remove, priced in degrees and then removed.
    ///
    /// Geometry: the friend is 2 m away horizontally and 1.2 m above the phone (a phone at chest height against a
    /// friend holding theirs low), 45° off the phone's axis, and the phone is held FLAT — which is what a user does
    /// when they look down at the screen to read an arrow. Under the old constant the azimuth is 30+° wrong; with a
    /// measured attitude it is right. This assertion fails on the pre-fix code (the only thing available there is the
    /// constant) and is why the fix is not cosmetic.
    func testConstantPitchIsBadlyWrongWhereTheFieldReportComplains() {
        let truePitchDeg = 0.0                      // phone held flat
        let elevationDeg = atan(1.2 / 2.0) * degreesPerRadian   // 2 m out, 1.2 m up
        let direction = deviceDirection(azimuthDeg: 45, elevationDeg: elevationDeg, pitchDeg: truePitchDeg)

        // Old behaviour, still reachable deliberately.
        let assumed = UWBDeviceAttitude.defaultAssumed
        XCTAssertFalse(assumed.isMeasured)
        let assumedAzimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: assumed)
        let assumedError = abs(delta(assumedAzimuth ?? 0, 45))

        // New behaviour.
        let measured = UWBDeviceAttitude.fromGravity(idealGravity(pitchDeg: truePitchDeg))
        let measuredAzimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: measured)
        let measuredError = abs(delta(measuredAzimuth ?? 0, 45))

        XCTAssertGreaterThan(assumedError, 20,
                             "the 45° constant must be badly wrong here, else this task was unnecessary: "
                             + "error was \(assumedError)°")
        XCTAssertLessThan(measuredError, 0.01,
                          "a measured attitude must remove it entirely: error was \(measuredError)°")
    }

    /// The same defect at the distance the complaint names, in both directions: it is not a constant offset the user
    /// could learn to ignore, it changes sign with the hold.
    func testTheConstantErrorHasNoStableSign() {
        let elevationDeg = atan(1.2 / 2.0) * degreesPerRadian
        var errors: [Double] = []
        for truePitchDeg in [0.0, 15.0, 45.0, 75.0] {
            let direction = deviceDirection(azimuthDeg: 45, elevationDeg: elevationDeg, pitchDeg: truePitchDeg)
            let assumedAzimuth = UWBFindAzimuth.relativeDegrees(from: direction, attitude: .defaultAssumed) ?? 0
            errors.append(delta(assumedAzimuth, 45))
        }
        XCTAssertTrue(errors.contains { $0 > 5 }, "some holds must err one way: \(errors)")
        XCTAssertTrue(errors.contains { $0 < -5 }, "and some the other: \(errors)")
        // At the assumed pitch itself the model is exact — the error is zero, not a floor.
        let exact = deviceDirection(azimuthDeg: 45, elevationDeg: elevationDeg, pitchDeg: 45)
        let exactAzimuth = UWBFindAzimuth.relativeDegrees(from: exact, attitude: .defaultAssumed) ?? 0
        XCTAssertEqual(delta(exactAzimuth, 45), 0, accuracy: 1e-4)
    }

    // MARK: - (b) no motion permission: the constant, and it says so

    func testNoMotionPermissionFallsBackToTheConstantAndSaysSo() {
        // No sample ever arrived / Motion & Fitness denied.
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(nil), .defaultAssumed)
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(x: nil, y: nil, z: nil), .defaultAssumed)
        // A zero-magnitude vector is not an attitude either (the adapter's own guard is |g| > 0.1 for step detection).
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, 0, 0)), .defaultAssumed)

        let fallback = UWBDeviceAttitude.fromGravity(nil)
        XCTAssertFalse(fallback.isMeasured)
        XCTAssertEqual(fallback.pitchRadians, UWBBearingSigma.pitchAssumptionRadians, accuracy: 1e-12)
        XCTAssertEqual(fallback.pitchSigmaRadians, UWBBearingSigma.pitchSigmaRadians, accuracy: 1e-12)
        XCTAssertEqual(fallback.debugValue, "assumed 45 deg")
        XCTAssertEqual(fallback.debugLabel, "pitch assumed 45 deg")

        // Degrading is SAFE: an assumed attitude still yields the bearing the app produced before this task, so a
        // permission refusal costs the fix, not the arrow.
        let direction = deviceDirection(azimuthDeg: 45, elevationDeg: 30, pitchDeg: 45)
        XCTAssertNotNil(UWBFindAzimuth.relativeDegrees(from: direction, attitude: fallback))
    }

    // MARK: - (c) NaN / infinite gravity never produces an arrow

    func testNonFiniteGravityNeverProducesAnArrow() {
        let nan = Double.nan
        let inf = Double.infinity
        // Through the factory: all degrade to the constant rather than propagating NaN.
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(nan, 0, -1)), .defaultAssumed)
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, inf, -1)), .defaultAssumed)
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, nan, nan)), .defaultAssumed)
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(x: nan, y: 0, z: -1), .defaultAssumed)

        // A hand-built `.measured` with junk must be refused, not projected: no azimuth means `directionSource` emits a
        // distance-only fix, which Find renders as "look around" — never an arrow.
        let junk = UWBDeviceAttitude.measured(gravity: SIMD3<Double>(nan, nan, nan))
        XCTAssertNil(UWBFindAzimuth.relativeDegrees(from: SIMD3<Float>(0, 0, -1), attitude: junk))
        let zero = UWBDeviceAttitude.measured(gravity: SIMD3<Double>(0, 0, 0))
        XCTAssertNil(UWBFindAzimuth.relativeDegrees(from: SIMD3<Float>(0, 0, -1), attitude: zero))
        // …and it cannot buy a confident wedge either.
        XCTAssertNil(UWBBearingSigma.degrees(from: SIMD3<Float>(0, 0, -1), attitude: junk))

        // A non-finite DIRECTION is refused under both attitudes (unchanged behaviour).
        let nanDirection = SIMD3<Float>(.nan, 0, 0)
        XCTAssertNil(UWBFindAzimuth.relativeDegrees(from: nanDirection, attitude: .defaultAssumed))
        XCTAssertNil(UWBFindAzimuth.relativeDegrees(from: nanDirection, attitude: UWBDeviceAttitude.fromGravity(idealGravity(pitchDeg: 10))))
    }

    /// An out-of-band magnitude is not an attitude sample: a phone in free fall, or a vector in the wrong units.
    func testGravityOutsideOneGIsNotAnAttitude() {
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, 0, -0.1)), .defaultAssumed)
        XCTAssertEqual(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, -1, -1) * 9.81), .defaultAssumed)
        XCTAssertTrue(UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, 0, -1)).isMeasured)
    }

    // MARK: - (d) the sigma reflects the residual, not the assumption

    /// The acceptance's core: same geometry, never a wider uncertainty, and strictly tighter wherever the assumed
    /// wedge was actually pitch-dominated (i.e. above the 3° SI floor). The sweep itself (`UWBBearingSigma`) is
    /// untouched — only its pitch and its pitch band changed.
    func testMeasuredSigmaIsNeverWiderThanTheAssumedSigmaForTheSameGeometry() {
        var strictlyTighter = 0
        var geometries = 0
        for elevationDeg in [0.0, 10.0, 20.0, 31.0, 45.0] {
            for pitchDeg in [0.0, 20.0, 45.0, 70.0, 90.0] {
                for azimuthDeg in [10.0, 45.0, 90.0, 180.0] {
                    let direction = deviceDirection(azimuthDeg: azimuthDeg, elevationDeg: elevationDeg, pitchDeg: pitchDeg)
                    let assumed = UWBBearingSigma.degrees(from: direction, attitude: .defaultAssumed)
                    let measured = UWBBearingSigma.degrees(
                        from: direction,
                        attitude: .fromGravity(idealGravity(pitchDeg: pitchDeg))
                    )
                    guard let assumed, let measured else {
                        return XCTFail("elev \(elevationDeg) pitch \(pitchDeg) az \(azimuthDeg): both sigmas must exist")
                    }
                    geometries += 1
                    XCTAssertLessThanOrEqual(measured, assumed,
                                             "elev \(elevationDeg) pitch \(pitchDeg) az \(azimuthDeg): measured "
                                             + "\(measured)° must never be wider than assumed \(assumed)°")
                    if assumed > UWBBearingSigma.minimumDegrees + 0.5 {
                        strictlyTighter += 1
                        XCTAssertLessThan(measured, assumed,
                                          "elev \(elevationDeg) pitch \(pitchDeg) az \(azimuthDeg): the wedge was "
                                          + "pitch-dominated at \(assumed)° and must be narrower with a measured "
                                          + "pitch, got \(measured)°")
                    }
                    XCTAssertGreaterThanOrEqual(measured, UWBBearingSigma.minimumDegrees,
                                                "the SI floor still applies: a wedge narrower than this is not evidence")
                    XCTAssertLessThanOrEqual(measured, UWBBearingSigma.maximumDegrees)
                }
            }
        }
        XCTAssertGreaterThan(strictlyTighter, geometries / 4,
                             "\(strictlyTighter) of \(geometries) geometries must be measurably tighter, else the "
                             + "fix is invisible")
    }

    /// The band ratio is exactly 10°→2°, and with the pitch measured that band no longer dominates: across the whole
    /// geometry sweep the sensitivity term stays BELOW the 3° SI floor, so the reported sigma becomes the floor. The
    /// 45° assumption on the same geometry reports the pitch term, which is the number this task removed.
    func testMeasuredBandCollapsesTheSigmaOntoTheSIFloorAndTheAssumptionDoesNot() {
        XCTAssertEqual(UWBBearingSigma.pitchSigmaRadians / UWBDeviceAttitude.measuredResidualSigmaRadians,
                       5.0, accuracy: 1e-9)

        // Every measured-pitch sigma in the sweep is the floor, never the pitch term.
        var sawAboveFloorUnderTheAssumption = 0
        var peakMeasured = 0.0
        for elevationDeg in [0.0, 10.0, 20.0, 31.0, 45.0] {
            for pitchDeg in [0.0, 20.0, 45.0, 70.0, 90.0] {
                for azimuthDeg in [10.0, 45.0, 90.0, 180.0] {
                    let direction = deviceDirection(azimuthDeg: azimuthDeg, elevationDeg: elevationDeg, pitchDeg: pitchDeg)
                    guard let measured = UWBBearingSigma.degrees(
                        from: direction,
                        attitude: .fromGravity(idealGravity(pitchDeg: pitchDeg))
                    ) else { return XCTFail("measured sigma must exist") }
                    peakMeasured = max(peakMeasured, measured)
                    XCTAssertEqual(measured, UWBBearingSigma.minimumDegrees, accuracy: 1e-9,
                                   "elev \(elevationDeg) pitch \(pitchDeg) az \(azimuthDeg): a 2° residual band "
                                   + "leaves the sigma on the SI floor, got \(measured)°")
                    let assumed = UWBBearingSigma.degrees(from: direction, attitude: .defaultAssumed) ?? 0
                    if assumed > UWBBearingSigma.minimumDegrees + 0.5 { sawAboveFloorUnderTheAssumption += 1 }
                }
            }
        }
        XCTAssertEqual(peakMeasured, UWBBearingSigma.minimumDegrees, accuracy: 1e-9)

        // The field geometry the complaint names — friend 1.2 m up at 2 m, 10° off the phone's axis, phone held flat —
        // priced both ways with the product API.
        let elevationDeg = atan(1.2 / 2.0) * degreesPerRadian
        let fieldDirection = deviceDirection(azimuthDeg: 10, elevationDeg: elevationDeg, pitchDeg: 0)
        let assumedHere = UWBBearingSigma.degrees(from: fieldDirection, attitude: .defaultAssumed) ?? 0
        let measuredHere = UWBBearingSigma.degrees(
            from: fieldDirection,
            attitude: .fromGravity(idealGravity(pitchDeg: 0))
        ) ?? 0
        XCTAssertEqual(assumedHere, 34.5495, accuracy: 0.05, "the 45° assumption's wedge here is 34.55°")
        XCTAssertEqual(measuredHere, UWBBearingSigma.minimumDegrees, accuracy: 1e-9,
                       "with the pitch measured the same wedge is the 3° floor")
        XCTAssertGreaterThan(sawAboveFloorUnderTheAssumption, 20,
                             "\(sawAboveFloorUnderTheAssumption) geometries must still show why the assumption was the "
                             + "widest term")
    }

    /// Geometry-driven degeneracy is NOT excused by a better pitch: a peer along the phone's own axis still reports the
    /// maximum, so Find still refuses the arrow. The fix narrows honest wedges, it does not unlock dishonest ones.
    func testOverheadPeerStillRefusesUnderAMeasuredAttitude() {
        for pitchDeg in [0.0, 45.0, 90.0] {
            let attitude = UWBDeviceAttitude.fromGravity(idealGravity(pitchDeg: pitchDeg))
            let p = pitchDeg / degreesPerRadian
            // Along the projection's own axis for this attitude: (0, sin p, cos p).
            let alongAxis = SIMD3<Float>(0, Float(sin(p)), Float(cos(p)))
            XCTAssertNil(UWBFindAzimuth.relativeDegrees(from: alongAxis, attitude: attitude),
                         "pitch \(pitchDeg): a peer on the projection axis must be refused, not guessed")
            XCTAssertEqual(UWBBearingSigma.degrees(from: alongAxis, attitude: attitude),
                           UWBBearingSigma.maximumDegrees,
                           "pitch \(pitchDeg): and the wedge must be wide enough to block an arrow")
        }
    }

    // MARK: - The debug line a field tester reads

    func testPitchSourceIsVisibleInTheFindPathLine() {
        let measured = UWBDeviceAttitude.fromGravity(idealGravity(pitchDeg: 37))
        XCTAssertEqual(measured.debugValue, "measured 37 deg")

        let line = FindPathStatus.line(FindPathStatus.Inputs(pitch: measured.debugValue))
        XCTAssertTrue(line.contains("pitch measured 37 deg"), line)

        let fallback = FindPathStatus.line(FindPathStatus.Inputs())
        XCTAssertTrue(fallback.contains("pitch assumed 45 deg"), fallback)
        // The rest of the line is unchanged: the pitch is an addition, not a rewrite.
        XCTAssertTrue(fallback.contains("find_sessions 0"), fallback)
        XCTAssertTrue(fallback.contains("turn walking 0 deg"), fallback)
    }

    /// A phone held flat is the case a user actually finds: `0 deg`, not `-0 deg`, and not `360 deg`.
    func testPitchLabelIsStableForAFlatHold() {
        let flat = UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, 0, -1))
        XCTAssertEqual(flat.pitchRadians, 0, accuracy: 1e-9)
        XCTAssertEqual(flat.debugValue, "measured 0 deg")
        let upsideDown = UWBDeviceAttitude.fromGravity(SIMD3<Double>(0, 0, 1))
        XCTAssertEqual(upsideDown.debugValue, "measured 180 deg")
    }
}
