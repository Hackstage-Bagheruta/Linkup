import XCTest
@testable import LinkUp

/// RADAR r6 (SPEC_CHANGE #6814) from the 2c543821 rules; `Radar6VectorTests` replays core vectors once pushed.
final class Radar6Tests: XCTestCase {
    private let lat = 43.9658
    private let lon = 28.6430
    /// Metres per degree of latitude / longitude at `lat`.
    private var mLat: Double { 111_195 }
    private var mLon: Double { 111_195 * cos(lat * .pi / 180) }

    private func fix(northM: Double = 0, eastM: Double = 0, acc: Double, t: Double) -> Radar6.Fix {
        Radar6.Fix(latitude: lat + northM / mLat, longitude: lon + eastM / mLon, accuracyM: acc, t: t)
    }

    private func own(acc: Double, age: Double = 1) -> Radar6.OwnNow {
        Radar6.OwnNow(latitude: lat, longitude: lon, accuracyM: acc, ageSec: age)
    }

    // MARK: Rule 1–2: point, halo, labels

    func testGPSFriendIsAlwaysAPointWithHalo() throws {
        // The field case: 15 m away, 8 m + 10 m accuracy. r5 sent this to the ring; r6 draws a point.
        let p = try XCTUnwrap(Radar6.plotGPS(now: 100, own: own(acc: 8), peer: fix(northM: 15, acc: 10, t: 99)))
        XCTAssertEqual(p.bearingDeg, 0, accuracy: 0.5)
        XCTAssertEqual(p.distanceM, 15, accuracy: 0.2)
        XCTAssertEqual(p.haloM, (64.0 + 100.0).squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(p.precision, .approximate)
        XCTAssertEqual(p.label, "~15 m")
        XCTAssertFalse(p.bearingKnown, "u < d <= 2u: direction not knowable (RADAR-PRECISION F2)")
    }

    func testLabelsByDistanceVersusHalo() {
        XCTAssertEqual(Radar6.label(distanceM: 12, haloM: 5), "12 m")        // d > 2u
        XCTAssertEqual(Radar6.label(distanceM: 10, haloM: 5), "~10 m")       // d = 2u
        XCTAssertEqual(Radar6.label(distanceM: 12, haloM: 8), "~12 m")       // u < d ≤ 2u
        XCTAssertEqual(Radar6.label(distanceM: 8, haloM: 8), "close by") // d = u: no halo number (RADAR-PRECISION F3)
        XCTAssertEqual(Radar6.label(distanceM: 3, haloM: 14.2), "close by")
        XCTAssertEqual(Radar6.precision(distanceM: 3, haloM: 14), .closeBy)
    }

    func testPeerRowNeverPrintsASubFiveMetreRssiNumber() {
        XCTAssertEqual(Radar6.peerRowText(proximityText: "Very close · About 1 m", rssiDistanceM: 1.2), "Close by")
        XCTAssertEqual(Radar6.peerRowText(proximityText: "Nearby", rssiDistanceM: 3), "Nearby")
        XCTAssertEqual(Radar6.peerRowText(proximityText: "Far", rssiDistanceM: 20), "Far")
        XCTAssertEqual(Radar6.peerRowText(proximityText: "Very close · About 2.5 m", rssiDistanceM: nil), "Very close · About 2.5 m")
    }

    func testCloseByHasNoKnownBearing() throws {
        let p = try XCTUnwrap(Radar6.plotGPS(now: 0, own: own(acc: 10, age: 0), peer: fix(eastM: 4, acc: 10, t: 0)))
        XCTAssertEqual(p.precision, .closeBy)
        XCTAssertEqual(p.bearingDeg, 90, accuracy: 0.5)
        XCTAssertEqual(p.label, "close by")
        XCTAssertFalse(p.bearingKnown, "d <= u: no bearing (F2)")
    }

    func testUWBPointHasNoHalo() throws {
        let p = try XCTUnwrap(Radar6.plotUWB(bearingDeg: -30, distanceM: 2.4))
        XCTAssertEqual(p.bearingDeg, 330, accuracy: 1e-9)
        XCTAssertEqual(p.haloM, 0)
        XCTAssertEqual(p.label, "2 m")
        XCTAssertNil(Radar6.plotUWB(bearingDeg: .nan, distanceM: 2))
    }

    // MARK: UWB halo from the bearing sigma (halo = d · tan σ, UWB-FIND-TOKEN wired at AppState.radar6PlotCore)

    /// Two Find ticks with a good compass: the #9044 rule needs `arrowEnterTicks` good ticks, and the tick decides
    /// the mode from `FindCompass.wedgeDeg` — the real product rule, not a copy of it.
    private func findOutputs(_ plot: Radar6.Plot, headingDeg: Double = 0) -> [FindCompass.Output] {
        var state = FindCompass.State()
        var outs: [FindCompass.Output] = []
        for tick in 0..<FindCompass.arrowEnterTicks {
            let out = FindCompass.step(plot: FindCompass.PlotInput(point: plot), headingDeg: headingDeg,
                                       headingAccuracyDeg: 5, prev: state, now: Double(tick))
            state = out.state
            outs.append(out)
        }
        return outs
    }

    func testUWBSigmaOfFortyDegreesShowsNoArrow() throws {
        // What `UWBBearingSigma` reports for a peer far from level with the phone (9f2d80e4): wide.
        let p = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: 40))
        XCTAssertEqual(p.haloM, 10 * tan(40.0 * .pi / 180), accuracy: 1e-9)
        let wedge = try XCTUnwrap(FindCompass.wedgeDeg(FindCompass.PlotInput(point: p)))
        XCTAssertEqual(wedge, 40, accuracy: 0.1)                    // halo = d·tan σ ⇒ wedge = σ
        XCTAssertGreaterThan(wedge, FindCompass.maxWedgeDeg)         // #9044: wider than 25° → no arrow
        let outs = findOutputs(p)
        XCTAssertEqual(outs.map(\.mode), [.lookAround, .lookAround])
        XCTAssertNil(outs.last?.arrowDeg)
        XCTAssertNil(outs.last?.wedgeDeg)
        XCTAssertEqual(outs.last?.distanceText, "same area")         // 10 m + 8.39 m halo, never "close by"
    }

    func testUWBSigmaOfSixDegreesShowsTheArrow() throws {
        // … and for a peer roughly level with the phone (v ≈ 0) the pitch assumption barely moves the azimuth.
        let p = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: 6))
        let wedge = try XCTUnwrap(FindCompass.wedgeDeg(FindCompass.PlotInput(point: p)))
        XCTAssertEqual(wedge, 6, accuracy: 0.1)
        XCTAssertLessThanOrEqual(wedge, FindCompass.maxWedgeDeg)
        let outs = findOutputs(p, headingDeg: 0)
        XCTAssertEqual(outs.first?.mode, .lookAround)                // hysteresis: one good tick is not an arrow
        let out = try XCTUnwrap(outs.last)
        XCTAssertEqual(out.mode, .arrow)
        XCTAssertEqual(try XCTUnwrap(out.arrowDeg), 90, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(out.wedgeDeg), wedge, accuracy: 1e-9)
    }

    func testUWBArrowRuleTurnsOverAtTheTwentyFiveDegreeWedge() throws {
        func mode(sigmaDeg: Double) throws -> FindCompass.Mode {
            let p = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: sigmaDeg))
            return try XCTUnwrap(findOutputs(p).last).mode
        }
        XCTAssertEqual(try mode(sigmaDeg: FindCompass.maxWedgeDeg), .arrow)          // 25° is still allowed …
        XCTAssertEqual(try mode(sigmaDeg: FindCompass.maxWedgeDeg + 1), .lookAround)  // … 26° is not
    }

    func testUWBWithoutSigmaIsExactlyTodaysPoint() throws {
        // The default argument is the whole compatibility story: every call site without a sigma keeps today's bytes.
        let plain = try XCTUnwrap(Radar6.plotUWB(bearingDeg: -30, distanceM: 2.4))
        let explicitNil = try XCTUnwrap(Radar6.plotUWB(bearingDeg: -30, distanceM: 2.4, bearingSigmaDeg: nil))
        XCTAssertEqual(plain, explicitNil)
        XCTAssertEqual(plain, Radar6.Plot(bearingDeg: 330, distanceM: 2.4, haloM: 0, precision: .precise, label: "2 m"))
        // Why this exists: a flat 0 is a zero-width cone, so the ≤ 25° rule could never gate a UWB arrow.
        XCTAssertEqual(FindCompass.wedgeDeg(FindCompass.PlotInput(point: plain)), 0)
    }

    func testUWBRefusesANonFiniteSigma() throws {
        // A sigma that is not a number is not a measurement. `UWBFindFeed.haloMeters` answers 0 for it, and a 0 halo
        // is a zero-width cone — i.e. an arrow for a fix whose sigma says nothing at all. Refuse the plot instead.
        XCTAssertNil(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: Double.nan))
        XCTAssertNil(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: Double.infinity))
        XCTAssertNil(Radar6.plotUWB(bearingDeg: 90, distanceM: 10, bearingSigmaDeg: -Double.infinity))
        // The distance and bearing guards are unchanged, sigma or no sigma.
        XCTAssertNil(Radar6.plotUWB(bearingDeg: 90, distanceM: .nan, bearingSigmaDeg: 6))
        XCTAssertNil(Radar6.plotUWB(bearingDeg: 90, distanceM: -1, bearingSigmaDeg: 6))
        XCTAssertNil(Radar6.plotUWB(bearingDeg: .nan, distanceM: 10, bearingSigmaDeg: 6))
    }

    func testUWBHaloClamp() throws {
        // `UWBFindFeed.haloMeters` clamps the ANGLE to 0…88° before the tangent: `tan 90°` is infinite, `tan 120°`
        // negative. The clamp is never on the halo itself — capping `haloM` would shrink `atan(u / d)` and hand an
        // arrow to a fix whose sigma refuses one.
        let tan88 = tan(88.0 * .pi / 180)
        let at120 = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 0, distanceM: 10, bearingSigmaDeg: 120))
        let at90 = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 0, distanceM: 10, bearingSigmaDeg: 90))
        let at88 = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 0, distanceM: 10, bearingSigmaDeg: 88))
        XCTAssertEqual(at120.haloM, 10 * tan88, accuracy: 1e-9)
        XCTAssertEqual(at90.haloM, at120.haloM)                      // both squeezed onto the 88° limit
        XCTAssertEqual(at88.haloM, at120.haloM)
        let negative = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 0, distanceM: 10, bearingSigmaDeg: -5))
        XCTAssertEqual(negative.haloM, 0)                            // a negative sigma is no uncertainty at all
        // Widest accepted sigma is still refused by the rule, and a nonsense distance cannot buy an arrow back.
        XCTAssertGreaterThan(try XCTUnwrap(FindCompass.wedgeDeg(FindCompass.PlotInput(point: at120))),
                             FindCompass.maxWedgeDeg)
        let far = try XCTUnwrap(Radar6.plotUWB(bearingDeg: 0, distanceM: 10_000, bearingSigmaDeg: 88))
        XCTAssertTrue(far.haloM.isFinite)
        XCTAssertGreaterThan(try XCTUnwrap(FindCompass.wedgeDeg(FindCompass.PlotInput(point: far))),
                             FindCompass.maxWedgeDeg)
    }

    func testNoGPSGivesTheList() {
        XCTAssertNil(Radar6.plotGPS(now: 0, own: own(acc: 0), peer: fix(acc: 5, t: 0)))
        XCTAssertNil(Radar6.plotGPS(now: 20, own: own(acc: 5, age: 11), peer: fix(acc: 5, t: 20)))   // own > 10 s
        XCTAssertNil(Radar6.plotGPS(now: 46, own: own(acc: 5), peer: fix(acc: 5, t: 0)))             // BLE > 45 s
        XCTAssertNotNil(Radar6.plotGPS(now: 50, own: own(acc: 5), peer: fix(northM: 30, acc: 5, t: 0), peerMaxAgeSec: 60)) // NET
        XCTAssertNil(Radar6.plotGPS(now: 0, own: nil, peer: fix(acc: 5, t: 0)))
    }

    // MARK: Rule 3: smoothing

    func testSmoothingWeightsByInverseAccuracySquared() throws {
        let s = try XCTUnwrap(Radar6.smoothFixes([
            fix(northM: 0, acc: 5, t: 100),   // w = 1/25
            fix(northM: 10, acc: 10, t: 102), // w = 1/100 → mean = 10 · 0.01 / 0.05 = 2 m
        ], now: 103))
        XCTAssertEqual((s.latitude - lat) * mLat, 2, accuracy: 0.01)
        // max(1/sqrt(Σw) = 4.47, newest accuracy 10) = 10: correlated-error floor.
        XCTAssertEqual(s.accuracyM, 10, accuracy: 1e-9)
        XCTAssertEqual(s.samples, 2)
        XCTAssertFalse(s.reset)
    }

    func testSmoothingAveragesOnly10sBeforeTheNewestWithinTTL() throws {
        let s = try XCTUnwrap(Radar6.smoothFixes([
            fix(northM: 20, acc: 5, t: 80), fix(northM: 0, acc: 5, t: 95),
        ], now: 100))
        XCTAssertEqual((s.latitude - lat) * mLat, 0, accuracy: 0.01)
        XCTAssertEqual(s.samples, 1)
        // A single 30 s old fix is still within the 45 s peer TTL; 46 s is not.
        XCTAssertNotNil(Radar6.smoothFixes([fix(acc: 5, t: 70)], now: 100))
        XCTAssertNil(Radar6.smoothFixes([fix(acc: 5, t: 54)], now: 100))
        XCTAssertNil(Radar6.smoothFixes([fix(acc: 5, t: 89)], now: 100, maxAgeSec: 10))
    }

    func testSmoothingResetsOnJumpOver3xAccuracy() throws {
        let s = try XCTUnwrap(Radar6.smoothFixes([
            fix(northM: 0, acc: 4, t: 100), fix(northM: 1, acc: 4, t: 101),
            fix(northM: 30, acc: 4, t: 102), // 29.5 m > 12 m → restart from here
            fix(northM: 31, acc: 4, t: 103),
        ], now: 103))
        XCTAssertEqual((s.latitude - lat) * mLat, 30.5, accuracy: 0.01)
        XCTAssertTrue(s.reset)
        // 10 m jump with acc 4 (> 12 m? no) keeps averaging.
        let k = try XCTUnwrap(Radar6.smoothFixes([fix(acc: 4, t: 0), fix(northM: 10, acc: 4, t: 1)], now: 1))
        XCTAssertEqual((k.latitude - lat) * mLat, 5, accuracy: 0.01)
    }

    // MARK: Rule 5: range, rim

    func testPickRange() {
        XCTAssertEqual(Radar6.pickRangeM(closestM: nil), 25)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 3), 25)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 25), 25)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 25.1), 50)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 99), 100)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 180), 250)
        XCTAssertEqual(Radar6.pickRangeM(closestM: 900), 250)
    }

    func testRimClamp() {
        let inside = Radar6.screenRadius(distanceM: 12.5, rangeM: 25, maxRadius: 100)
        XCTAssertEqual(inside.radius, 50, accuracy: 1e-9)
        XCTAssertFalse(inside.clamped)
        let out = Radar6.screenRadius(distanceM: 400, rangeM: 250, maxRadius: 100)
        XCTAssertEqual(out.radius, 100)
        XCTAssertTrue(out.clamped)
    }

    // MARK: Rule 4: list

    func testNoDirectionListLabel() {
        XCTAssertEqual(Radar6.listLabel(rssiDistanceM: 7.6), "Nearby, no direction (~8 m)")
        XCTAssertEqual(Radar6.listLabel(rssiDistanceM: 0.2), "Close by, no direction")
        XCTAssertEqual(Radar6.listLabel(rssiDistanceM: nil), "Nearby, no direction")
    }

    // MARK: Find helpers

    func testWarmerColderTrend() {
        XCTAssertEqual(Radar6.rssiTrend([(0, -80), (1, -78), (3, -75)]), .warmer)
        XCTAssertEqual(Radar6.rssiTrend([(0, -70), (3, -74)]), .colder)
        XCTAssertEqual(Radar6.rssiTrend([(0, -70), (3, -70.5)]), .steady)
        XCTAssertEqual(Radar6.rssiTrend([(0, -70), (1, -60)]), .steady) // under 3 s of data
    }

    func testHapticEvery2mOfApproach() {
        var anchor: Double? = nil
        var fired = 0
        for d in stride(from: 10.0, through: 2.0, by: -0.5) {
            let r = Radar6.approachHaptic(distanceM: d, anchorM: anchor)
            anchor = r.anchorM
            if r.fire { fired += 1 }
        }
        XCTAssertEqual(fired, 4) // 8, 6, 4, 2
        // Walking away more than 2 m re-anchors without a tick.
        let away = Radar6.approachHaptic(distanceM: 5, anchorM: 2)
        XCTAssertFalse(away.fire)
        XCTAssertEqual(away.anchorM, 5)
    }

    func testWarmerColderZone() {
        XCTAssertTrue(Radar6.usesWarmerColder(distanceM: 9, haloM: 3))
        XCTAssertTrue(Radar6.usesWarmerColder(distanceM: 14, haloM: 14))
        XCTAssertFalse(Radar6.usesWarmerColder(distanceM: 30, haloM: 8))
    }

    // MARK: Find sender rate (proposal #6829)

    private func input(now: UInt32, lastTx: UInt32?, find: Bool = false, lastReqAt: UInt32? = nil, radarOpen: Bool = false) -> Radar3.SenderInput {
        Radar3.SenderInput(
            now: now, sharingEnabled: true, radarOpen: radarOpen, appForeground: true, backgroundLocation: false,
            friendHasKey: true, friendSeenAgo: 1, lastTxAt: lastTx,
            reqUntil: lastReqAt.map { $0 + Radar3.reqWindowSec },
            ownFix: Radar3.OwnFixState(ageSec: 1, accuracyMeters: 5),
            findMode: find, lastReqAt: lastReqAt
        )
    }

    func testFinderSendsReqEvery2s() {
        XCTAssertEqual(Radar3.senderDecision(input(now: 102, lastTx: 100, find: true)),
                       .send(flags: LocPlaintext.flagReq, coords: true, intervalSec: 2))
        XCTAssertEqual(Radar3.senderDecision(input(now: 101, lastTx: 100, find: true)), .skip(reason: "rate"))
    }

    func testFoundFriendAnswersEvery2sWhileReqIsFresh() {
        XCTAssertEqual(Radar3.senderDecision(input(now: 102, lastTx: 100, lastReqAt: 101)),
                       .send(flags: 0, coords: true, intervalSec: 2))
        // REQ older than 3 s: back to the 5 s fast rate.
        XCTAssertEqual(Radar3.senderDecision(input(now: 106, lastTx: 104, lastReqAt: 100)), .skip(reason: "rate"))
        XCTAssertEqual(Radar3.senderDecision(input(now: 109, lastTx: 104, lastReqAt: 100)),
                       .send(flags: 0, coords: true, intervalSec: 5))
    }

    func testRadarOpenWithoutFindKeeps5s() {
        XCTAssertEqual(Radar3.senderDecision(input(now: 102, lastTx: 100, radarOpen: true)), .skip(reason: "rate"))
    }

    func testReceiverRecordsLastReqAt() {
        let req = LocPlaintext(latE7: 0, lonE7: 0, accuracyDm: 0, seq: 1, locFlags: LocPlaintext.flagReq | LocPlaintext.flagNoFix)
        let e = Radar3.applyReceived(nil, req, now: 500)
        XCTAssertEqual(e.lastReqAt, 500)
        let plain = LocPlaintext(latE7: 439_658_000, lonE7: 286_430_000, accuracyDm: 50, seq: 2)
        XCTAssertEqual(Radar3.applyReceived(e, plain, now: 503).lastReqAt, 500)
    }
}
