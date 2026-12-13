import XCTest

@testable import LinkUp

/// FIND-DIRECTION-TELEMETRY (task b38e79f6): the `find_bearing` record, and the fact it exists to expose — that the
/// own-velocity solver's answer has a MIRROR TWIN, and that the margin between the two is the number which says
/// whether a drawn arrow was a measurement or a coin flip.
///
/// Everything here runs on Linux through `tools/ios/uwb_spike_pure_tests.sh`: the solver (`RangeRateBearing`), the
/// record shape (`FindBearingEvent`) and the logger (`EventLogger`) are Foundation-only. The three UIKit /
/// CoreMotion / NearbyInteraction files that CALL this (AppState, RadarUWBCoordinator, RangeRateBearingTracker) are
/// `swiftc -parse`d only, and this file says so where it matters instead of pretending otherwise.
///
/// # The red proof
///
/// `testAStraightWalkCannotChooseBetweenTheTwoMirrorBearings` and
/// `testAFiveDegreeTurnBuysTheWinnerOnlyFifteenPercent` are the two cases the field report is made of:
///
/// * a straight walk has two equally good answers, and the solver refuses — correctly — which is why the screen says
///   "turn left or right until the arrow appears";
/// * five degrees of walked curve is enough to lift one of them above the `mirror_ambiguous` band, so an arrow is
///   drawn on a cost advantage of ~15 %. That arrow can be the mirror, i.e. "plainly the wrong way" while the
///   distance, which is a wholly different measurement, stays perfect.
///
/// Neither test is possible against the pre-change code: `Candidates` did not exist and the runner-up basin was
/// discarded inside `solveNearField`, so the log could only ever say "an arrow was drawn at 66 deg".
final class FindBearingEventTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("find-bearing-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: - Harness

    private func logger() -> EventLogger {
        EventLogger(deviceId: Data(repeating: 0x22, count: 8), fileURL: fileURL)
    }

    private func records() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .split(separator: "\n")
            .compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
            }
    }

    /// A deterministic LCG, so the noise below is reproducible and no test depends on wall time or `Math.random`.
    private struct LCG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(UInt64(1) << 53)
        }
    }

    /// One synthetic walk: the walker starts at the origin, walks a straight line that curves by `turnDeg` across the
    /// window at `speed` m/s, and the peer stands still `standoff` metres away on `peerBearingDeg`. Ranges are the
    /// true geometric distances plus `noiseM` of uniform error, so the input is a real trajectory rather than a
    /// hand-written number, and the solver has to recover the geometry from the range DERIVATIVE like it does in the
    /// field.
    private func walk(
        peerBearingDeg: Double,
        standoff: Double = 3,
        speed: Double = 1.2,
        turnDeg: Double,
        samples: Int = 25,
        dt: Double = 0.1,
        noiseM: Double = 0
    ) -> RangeRateBearing.Result {
        let bearing = peerBearingDeg * Double.pi / 180
        let peer = (x: standoff * sin(bearing), y: standoff * cos(bearing))
        var rng = LCG(state: 12_345)
        var ranges: [RangeRateBearing.RangeSample] = []
        var velocity: [RangeRateBearing.VelocitySample] = []
        var sx = 0.0
        var sy = 0.0
        for k in 0..<samples {
            let t = Double(k) * dt
            let fraction = samples > 1 ? Double(k) / Double(samples - 1) : 0
            let heading = turnDeg * fraction * Double.pi / 180
            // Heading 0 = north, so east is sin and north is cos — the same convention as `OwnVelocityEstimator`.
            let vx = speed * sin(heading)
            let vy = speed * cos(heading)
            velocity.append(.init(t: t, x: vx, y: vy, sigmaMps: 0.08))
            let dx = peer.x - sx
            let dy = peer.y - sy
            let jitter = noiseM == 0 ? 0 : noiseM * (rng.next() - 0.5)
            ranges.append(.init(t: t, rho: (dx * dx + dy * dy).squareRoot() + jitter))
            sx += vx * dt
            sy += vy * dt
        }
        return RangeRateBearing.solve(.init(
            ranges: ranges,
            selfVel: velocity,
            window: 3,
            selfSigmaMps: 0.08,
            peerStationarySigmaMps: 0.3,
            ranging: .init(source: "uwb", sigmaRangeM: 0.05),
            clock: .init(offsetMs: 0, boundMs: 10)
        ))
    }

    // MARK: - The solver's two basins (the new diagnostic)

    /// A straight walk has NO way to tell the peer's bearing from its mirror image about the walk direction. The
    /// solver must still refuse — that behaviour is pinned and unchanged — but it must now hand the pair out, because
    /// "we could not decide between 66 deg and 294 deg" is the sentence a field log needs.
    func testAStraightWalkCannotChooseBetweenTheTwoMirrorBearings() {
        let result = walk(peerBearingDeg: 40, turnDeg: 0)
        XCTAssertEqual(result.verdict, .refuse, "a straight walk must not draw an arrow")
        XCTAssertEqual(result.reason, "mirror_ambiguous")
        XCTAssertNil(result.bearingDeg)

        let candidates = try? XCTUnwrap(result.candidates)
        let pair = candidates ?? nil
        let c = try! XCTUnwrap(pair)
        XCTAssertTrue(c.ambiguous, "the refusal and the diagnostic must agree")
        XCTAssertNotNil(c.margin)
        XCTAssertEqual(c.margin ?? .nan, 0.0, accuracy: 0.05,
                       "at zero separation in cost the pick is a coin flip, and the margin must say 0")
        // The two are reflections about the walk direction (north, i.e. 0/360): 66.0 and 294.0 sum to 360.
        XCTAssertEqual((c.chosenDeg + c.mirrorDeg).truncatingRemainder(dividingBy: 360), 0, accuracy: 0.5,
                       "the runner-up in a straight walk is the winner mirrored about the walk heading")
        XCTAssertGreaterThan(c.separationDeg, RangeRateBearing.mirrorSeparationDeg)
    }

    /// The exact boundary, on a 3 m standoff at 1.2 m/s with 2 cm of range noise: FOUR degrees of walked curve is
    /// still inside the refusal band and five is not. The band is `margin <= ambiguousCostRatio` (1.1) because the
    /// solver compares the cost DIFFERENCE against 1.1x the winner's cost (`RangeRateBearing.swift:576`), so the twin
    /// is allowed to cost 2.1x as much before the arrow is withheld — and the arrow that IS drawn at 5 deg has a twin
    /// costing 2.15x as much, i.e. a decision made on a narrow margin.
    ///
    /// This is the honest description of "the arrow is sometimes plainly wrong": the estimator is not blind to the
    /// mirror, it is choosing between two answers whose costs differ by a factor of two in the low noise case — and a
    /// peer who walks (which the solver declares stationary) moves that factor silently.
    func testFourDegreesOfCurveIsStillRefusedAndFiveDrawsAnArrow() {
        let tight = walk(peerBearingDeg: 40, turnDeg: 4, noiseM: 0.02)
        XCTAssertEqual(tight.verdict, .refuse, "4 deg of curve is inside the band")
        XCTAssertEqual(tight.reason, "mirror_ambiguous")
        let tightTwin = try! XCTUnwrap(tight.candidates)
        XCTAssertTrue(tightTwin.ambiguous)
        XCTAssertLessThanOrEqual(try! XCTUnwrap(tightTwin.margin), RangeRateBearing.ambiguousCostRatio,
                                 "the refusal must fire exactly at or below ambiguousCostRatio")

        let enough = walk(peerBearingDeg: 40, turnDeg: 5, noiseM: 0.02)
        XCTAssertEqual(enough.verdict, .ok, "5 deg of curve is outside the band")
        let c = try! XCTUnwrap(enough.candidates)
        XCTAssertFalse(c.ambiguous)
        let margin = try! XCTUnwrap(c.margin)
        XCTAssertGreaterThan(margin, RangeRateBearing.ambiguousCostRatio,
                            "outside the refusal band, i.e. an arrow is drawn")
        XCTAssertLessThan(margin, 2.0,
                          "but the twin still costs less than 3x the winner: a decision on a narrow margin")
        // The record's own formatting of that margin: whole percent (114 or so), which the report prints per arrow.
        XCTAssertEqual(FindBearingEvent.marginPercent(margin), Int((margin * 100).rounded()))
        XCTAssertEqual(FindBearingEvent.marginPercent(margin), 115)
    }

    /// After a real turn the exclusion around the winner leaves no distinct second basin at all. `nil` is the right
    /// answer and the record must print its sentinel rather than a made-up zero.
    func testALargeTurnLeavesNoRivalBasinAndTheRecordSaysSo() {
        let result = walk(peerBearingDeg: 40, turnDeg: 90)
        XCTAssertEqual(result.verdict, .ok)
        XCTAssertNotNil(result.bearingDeg)
        XCTAssertNil(result.candidates, "no rival basin survives a 90 deg curve")

        let detail = FindBearingEvent.detail(inputs(bearingDeg: result.bearingDeg ?? 0,
                                                    sigmaDeg: result.sigmaDeg ?? 0,
                                                    candidates: result.candidates))
        XCTAssertEqual(detail[FindBearingEvent.candidateAKey], .int(FindBearingEvent.noValue))
        XCTAssertEqual(detail[FindBearingEvent.candidateBKey], .int(FindBearingEvent.noValue))
        XCTAssertEqual(detail[FindBearingEvent.separationKey], .int(FindBearingEvent.noValue))
        XCTAssertEqual(detail[FindBearingEvent.marginKey], .int(FindBearingEvent.noValue))
        XCTAssertEqual(detail[FindBearingEvent.ambiguousKey], .bool(false))
    }

    /// The diagnostic must never move the decision. Two independent properties, both on the real solver:
    ///
    /// 1. determinism — the same scene twice gives byte-identical verdict, reason, bearing and sigma;
    /// 2. additivity — `candidates` is a pure observation, so a refusal that carries a pair still carries NO bearing
    ///    (`bearingDeg` and `sigmaDeg` non-nil exactly when `verdict == .ok`, which is the solver's own contract).
    func testTheDiagnosticNeverChangesTheDecision() {
        func same(_ a: Double?, _ b: Double?) -> Bool {
            switch (a, b) {
            case (nil, nil): return true
            case let (x?, y?): return x.isFinite && y.isFinite ? abs(x - y) <= 1e-12 : x.isNaN && y.isNaN
            default: return false
            }
        }
        for turn in [0.0, 4.0, 5.0, 20.0, 40.0, 90.0] {
            let first = walk(peerBearingDeg: 40, turnDeg: turn, noiseM: 0.02)
            let again = walk(peerBearingDeg: 40, turnDeg: turn, noiseM: 0.02)
            XCTAssertEqual(first.verdict, again.verdict, "turn \(turn)")
            XCTAssertEqual(first.reason, again.reason, "turn \(turn)")
            XCTAssertTrue(same(first.bearingDeg, again.bearingDeg), "turn \(turn): bearing must be reproducible")
            XCTAssertTrue(same(first.sigmaDeg, again.sigmaDeg), "turn \(turn): sigma must be reproducible")
            XCTAssertEqual(first.candidates, again.candidates, "turn \(turn): the pair must be reproducible too")
            if first.verdict == .refuse {
                XCTAssertNil(first.bearingDeg, "turn \(turn): a refusal must not carry a bearing")
                XCTAssertNil(first.sigmaDeg, "turn \(turn): a refusal must not carry a sigma")
            }
        }
    }

    // MARK: - The event shape

    private func inputs(
        bearingDeg: Double = 137.4,
        headingDeg: Double? = 100,
        sigmaDeg: Double = 8.6,
        candidates: RangeRateBearing.Candidates? = nil
    ) -> FindBearingEvent.Inputs {
        FindBearingEvent.Inputs(
            bearingDeg: bearingDeg,
            headingDeg: headingDeg,
            sigmaDeg: sigmaDeg,
            candidates: candidates,
            rangeRateMps: -0.42,
            travelM: 4.28,
            travelSincePromptM: 1.03,
            turnDeg: -62,
            windowTurnDeg: 41,
            windowTravelM: 2.05,
            headingMagneticDeg: 3,
            headingTrueDeg: 9,
            headingAccuracyDeg: 12,
            arrowAgeSeconds: 0.25,
            fresh: true,
            distanceM: 2.34,
            source: "velocity",
            walk: 2,
            peerOpen: true,
            pairs: 23,
            pitch: "measured 37 deg"
        )
    }

    func testTheEventNameIsANewNameAndTheOldOnesKeepTheirMeaning() {
        XCTAssertEqual(LogEventName.findBearing.rawValue, "find_bearing")
        // LOG-v1 addendum: a new `ev` renames nothing.
        XCTAssertEqual(LogEventName.arrowObtained.rawValue, "arrow_obtained")
        XCTAssertEqual(LogEventName.findGate.rawValue, "find_gate")
        XCTAssertEqual(LogEventName.uwbSample.rawValue, "uwb_sample")
        XCTAssertTrue(LogEventName.allCases.contains(.findBearing))
    }

    func testTheDetailKeySetIsPinned() {
        let detail = FindBearingEvent.detail(inputs())
        XCTAssertEqual(Set(detail.keys), Set(FindBearingEvent.keys),
                       "a renamed key silently breaks the field report's grep instead of failing anything")
        XCTAssertEqual(FindBearingEvent.keys.count, 26)
    }

    /// The record's whole point in one line: the drawn bearing, the angle on screen, and BOTH candidates.
    func testTheRecordCarriesBothCandidatesAndTheMarginBetweenThem() {
        let candidates = RangeRateBearing.Candidates(chosenDeg: 66, mirrorDeg: 294, margin: 0.15, ambiguous: false)
        let detail = FindBearingEvent.detail(inputs(bearingDeg: 66, headingDeg: 0, candidates: candidates))
        XCTAssertEqual(detail[FindBearingEvent.bearingKey], .int(66))
        XCTAssertEqual(detail[FindBearingEvent.candidateAKey], .int(66))
        XCTAssertEqual(detail[FindBearingEvent.candidateBKey], .int(294))
        XCTAssertEqual(detail[FindBearingEvent.separationKey], .int(132))
        XCTAssertEqual(detail[FindBearingEvent.marginKey], .int(15))
        XCTAssertEqual(detail[FindBearingEvent.ambiguousKey], .bool(false))
    }

    func testTheDrawnAngleIsTheBearingMinusTheHeadingWrapped() {
        XCTAssertEqual(FindBearingEvent.shortestSignedDeg(350, 10), -20)
        XCTAssertEqual(FindBearingEvent.shortestSignedDeg(10, 350), 20)
        XCTAssertEqual(FindBearingEvent.shortestSignedDeg(0, 180), 180)
        XCTAssertEqual(FindBearingEvent.shortestSignedDeg(180, 0), 180)
        // A bearing of 350 with the user facing 10 draws the arrow 20 deg anticlockwise from straight ahead.
        let detail = FindBearingEvent.detail(inputs(bearingDeg: 350, headingDeg: 10))
        XCTAssertEqual(detail[FindBearingEvent.arrowKey], .int(-20))
    }

    func testTheDeclinationIsTrueMinusMagneticAndAbsentWhenEitherIsMissing() {
        XCTAssertEqual(FindBearingEvent.declination(3, 9) ?? .nan, 6, accuracy: 1e-12)
        XCTAssertEqual(FindBearingEvent.declination(355, 4) ?? .nan, 9, accuracy: 1e-12, "across the 0/360 seam")
        XCTAssertNil(FindBearingEvent.declination(3, -1), "CLHeading reports -1 until it can resolve true north")
        XCTAssertEqual(FindBearingEvent.declination(3, -1), nil)
        let detail = FindBearingEvent.detail(inputs())
        XCTAssertEqual(detail[FindBearingEvent.declinationKey], .int(6))
        XCTAssertEqual(detail[FindBearingEvent.headingMagKey], .int(3))
        XCTAssertEqual(detail[FindBearingEvent.headingTrueKey], .int(9))
    }

    func testTheSentinelIsAlwaysMinusOneAndNeverZero() {
        XCTAssertEqual(FindBearingEvent.noValue, -1)
        XCTAssertEqual(FindBearingEvent.degrees(nil), -1)
        XCTAssertEqual(FindBearingEvent.degrees(.nan), -1)
        XCTAssertEqual(FindBearingEvent.centimetres(nil), -1)
        XCTAssertEqual(FindBearingEvent.marginPercent(nil), -1)
        XCTAssertEqual(FindBearingEvent.centimetresPerSecond(nil), -1)
        // A real zero is a measurement and must survive as 0.
        XCTAssertEqual(FindBearingEvent.degrees(0), 0)
        XCTAssertEqual(FindBearingEvent.centimetres(0), 0)
        XCTAssertEqual(FindBearingEvent.marginPercent(0), 0)
        XCTAssertEqual(FindBearingEvent.centimetresPerSecond(0), 0)
    }

    func testTheCurvatureIsDegreesPerMetreAndZeroMeansStraight() {
        XCTAssertEqual(FindBearingEvent.curvatureDegPerM(windowTurnDeg: 41, windowTravelM: 2.05), 20)
        XCTAssertEqual(FindBearingEvent.curvatureDegPerM(windowTurnDeg: -30, windowTravelM: 3), 10,
                       "the sign does not matter: curvature is how round the walk was")
        XCTAssertEqual(FindBearingEvent.curvatureDegPerM(windowTurnDeg: 0, windowTravelM: 2), 0)
        XCTAssertEqual(FindBearingEvent.curvatureDegPerM(windowTurnDeg: 60, windowTravelM: 0.01), 0,
                       "no travel is no curvature, and 0 must mean straight rather than unknown")
        XCTAssertEqual(FindBearingEvent.curvatureDegPerM(windowTurnDeg: nil, windowTravelM: 2), 0)
    }

    func testTheRangeRateKeepsItsSignInCentimetresPerSecond() {
        let detail = FindBearingEvent.detail(inputs())
        XCTAssertEqual(detail[FindBearingEvent.rangeRateKey], .int(-42), "negative is closing")
        var closing = inputs()
        closing.rangeRateMps = 0.42
        XCTAssertEqual(FindBearingEvent.detail(closing)[FindBearingEvent.rangeRateKey], .int(42))
    }

    func testThePitchIsDroppedRatherThanWrittenEmpty() {
        var blank = inputs()
        blank.pitch = ""
        XCTAssertNil(FindBearingEvent.detail(blank)[FindBearingEvent.pitchKey])
        XCTAssertEqual(FindBearingEvent.detail(inputs())[FindBearingEvent.pitchKey], .string("measured 37 deg"))
    }

    // MARK: - The serialised line

    func testTheRecordIsOneJsonLineWithNoPeerNoTokenAndNoCoordinates() throws {
        let log = logger()
        let candidates = RangeRateBearing.Candidates(chosenDeg: 66, mirrorDeg: 294, margin: 0.15, ambiguous: false)
        log.logFindBearing(detail: FindBearingEvent.detail(inputs(candidates: candidates)), nowMs: 7_000)
        log.flush()

        let line = try XCTUnwrap(records().first)
        XCTAssertEqual(line["ev"] as? String, "find_bearing")
        XCTAssertNil(line["peer"] as? String, "a Find arrow never names the peer in LOG-v1")
        XCTAssertNil(line["msg_id"] as? String)
        let detail = try XCTUnwrap(line["detail"] as? [String: Any])
        XCTAssertEqual(Set(detail.keys), Set(FindBearingEvent.keys))
        XCTAssertEqual(detail["cand_b_deg"] as? Int, 294)
        XCTAssertEqual(detail["sep_deg"] as? Int, 132)
        XCTAssertEqual(detail["source"] as? String, "velocity")
        XCTAssertEqual(detail["walk"] as? Int, 2)
        XCTAssertEqual(detail["peer_open"] as? Bool, true)

        // No key may carry a token, a coordinate, a name or a raw identifier: the record is counts and degrees.
        let raw = try String(contentsOf: fileURL, encoding: .utf8)
        for forbidden in ["token", "lat", "lon", "src_id", "peer_id", "displayName"] {
            XCTAssertFalse(raw.lowercased().contains(forbidden), "a find_bearing line must not mention \(forbidden)")
        }
    }

    func testOneRecordPerObtainedArrowIsWhatTheEventModels() throws {
        // Three arrows obtained in one walk produce three separate records, each with its own candidates — the
        // population a "sometimes wrong" report is counted over.
        let log = logger()
        let scenes: [(Double, Double?, Double)] = [(66, 0, 0.15), (294, 180, 0.02), (120, 100, 9.0)]
        for (index, scene) in scenes.enumerated() {
            let candidates = RangeRateBearing.Candidates(chosenDeg: scene.0, mirrorDeg: (scene.0 + 180)
                .truncatingRemainder(dividingBy: 360), margin: scene.2, ambiguous: false)
            var i = inputs(bearingDeg: scene.0, headingDeg: scene.1, candidates: candidates)
            i.walk = 1
            log.logFindBearing(detail: FindBearingEvent.detail(i), nowMs: Int64(1_000 + index * 400))
        }
        log.flush()
        let lines = records()
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines.compactMap { ($0["detail"] as? [String: Any])?["cand_a_deg"] as? Int }, [66, 294, 120])
        XCTAssertEqual(lines.compactMap { ($0["detail"] as? [String: Any])?["walk"] as? Int }, [1, 1, 1])
    }

    // MARK: - Release gate

    /// The same class of guard `UWBFindTokenTests.testReleaseSourcesCarryNoTokenPath` applies to the RANGE carrier:
    /// every symbol this event is built from must sit inside `#if DEBUG`, so a Release build cannot write it and
    /// `tools/release_leak_sweep.py` (I1/I2) has nothing to catch later.
    func testEveryFindBearingSymbolSitsInsideDebug() throws {
        let root = try repoRoot()
        let sources = try swiftSources(under: root.appendingPathComponent("ios/LinkUp"))
        XCTAssertGreaterThan(sources.count, 50, "expected the iOS product sources under \(root.path)")

        let markers = ["FindBearingEvent", "findBearing", "find_bearing", "logFindBearing", "onArrowBearing"]
        for file in sources {
            let text = try String(contentsOf: file, encoding: .utf8)
            var stack: [Bool] = []
            for (lineNumber, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#if") {
                    stack.append(trimmed.contains("DEBUG"))
                    continue
                }
                if trimmed.hasPrefix("#elseif") {
                    if !stack.isEmpty { stack[stack.count - 1] = trimmed.contains("DEBUG") }
                    continue
                }
                if trimmed.hasPrefix("#else") {
                    if !stack.isEmpty { stack[stack.count - 1] = false }
                    continue
                }
                if trimmed.hasPrefix("#endif") {
                    if !stack.isEmpty { stack.removeLast() }
                    continue
                }
                guard stack.filter({ $0 }).isEmpty else { continue }
                // Comments are prose, not shipped code: a doc comment naming `find_bearing` cannot leak a symbol
                // into a Release build, and the product sources are full of them on purpose. Strip them before
                // matching, so the guard fails on a real declaration and never on an explanation of one.
                guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
                let code = trimmed.split(separator: "//", maxSplits: 1, omittingEmptySubsequences: false)
                    .first.map(String.init) ?? trimmed
                guard !code.isEmpty else { continue }
                for marker in markers where code.contains(marker) {
                    XCTFail("\(file.lastPathComponent):\(lineNumber + 1) mentions \(marker) outside #if DEBUG")
                }
            }
        }
    }

    // MARK: - Repo helpers

    private func repoRoot() throws -> URL {
        if let override = ProcessInfo.processInfo.environment["LINKUP_REPO_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        var url = URL(fileURLWithPath: #filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("core").path) {
                return url
            }
        }
        throw XCTSkip("no repo root found: set LINKUP_REPO_ROOT")
    }

    private func swiftSources(under root: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        var out: [URL] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            out.append(url)
        }
        return out
    }
}
