import XCTest

@testable import LinkUp

/// FIND-DISTANCE-TRUTH (task `727cf0a4`): the distance the human lead ruled is the truth, as the tests that keep Find
/// and the spike saying the same thing.
///
/// The lead's ruling: the DEBUG UWB spike's meter is the distance truth, so Find must show the same measured number
/// instead of only a band, must prefer a live UWB fix over a GPS/RSSI plot for the same friend, must not mark a
/// measured UWB row as an RSSI estimate, and must keep showing the last sample with its age instead of blanking at
/// 2 s.
///
/// The user copy carries **metres only, one decimal, no sigma** — the sigma lives in the internal wedge gate and the
/// DEBUG line, and the tests for it are separate (`testTheInternalSigmaStillGatesTheWedge`).
final class UWBFindDistanceParityTests: XCTestCase {
    // MARK: - Parity: one distance, one user-visible string

    /// The task's number, both ways: the spike's product-shaped row (`UWBSpikeFinding.label`) and Find's measured copy
    /// (`UWBFindDistance.copy`) must render `2.34 m` identically, one decimal, no sigma.
    func testTwoPointThreeFourMetresRendersTheSameStringOnBothSides() {
        let spike = UWBSpikeFinding.label(distanceMeters: 2.34)
        let find = UWBFindDistance.copy(2.34)

        XCTAssertEqual(spike, "~2.3 m")
        XCTAssertEqual(find, spike, "Find must show the number the spike shows, or one of them is lying")
        XCTAssertEqual(find, "~2.3 m")
        // One decimal: `2.34` must not leak two, and nothing numeric may follow but the unit.
        XCTAssertFalse(find!.contains("2.34"))
        XCTAssertFalse(find!.contains("±"))
        XCTAssertFalse(find!.contains("°"))
        XCTAssertFalse(find!.lowercased().contains("sigma"))
        XCTAssertFalse(find!.contains("+/-"))
    }

    /// The same value as the spike's *instrument* row prints it (two decimals), next to the user copy (one decimal):
    /// two different audiences, one source value, and only one of them is product copy.
    func testTheTwoDecimalFigureIsTheDebugInstrumentAndNotTheUserCopy() {
        var sheet = UWBSpikeResultsSheet()
        sheet.capture(UWBSpikeObservation(
            reading: UWBSpikeFinding.declare(distanceMeters: 2.34, relativeAzimuthDeg: nil,
                                             azimuthSampledAt: nil, now: 0),
            distanceMeters: 2.34,
            phase: "running · direction expected: false"
        ))
        XCTAssertEqual(sheet.rows[0].distanceCell, "2.34", "the spike's tape-check figure keeps two decimals")
        XCTAssertEqual(UWBFindDistance.copy(2.34), "~2.3 m", "the user copy is one decimal")
    }

    /// Deliberately driven from `Float`, because that is how the distance arrives (`NINearbyObject.distance` is a
    /// `Float`) and both sides then format the SAME underlying value: `Double(Float(1.05))` is 1.04999995…, so both
    /// must print `~1.0 m`. Feeding one side a Double literal and the other a Float would test the rounding of two
    /// different numbers instead of parity.
    func testEveryDistanceRendersTheSameOnBothSides() {
        for meters: Float in [0.5, 1.0, 1.04, 1.05, 2.0, 2.34, 3.25, 5.0, 8.49, 12.0, 24.96] {
            XCTAssertEqual(UWBFindDistance.copy(Double(meters)), UWBSpikeFinding.label(distanceMeters: meters),
                           "parity broke at \(meters) m")
        }
    }

    /// Under a metre the spike says so in words and so does Find — the same words.
    func testUnderAMetreBothSayTheSameWords() {
        XCTAssertEqual(UWBSpikeFinding.label(distanceMeters: 0.4), "Close by")
        XCTAssertEqual(UWBFindDistance.copy(0.4), "Close by")
        XCTAssertEqual(UWBFindDistance.copy(0.99), "Close by")
        XCTAssertEqual(UWBFindDistance.copy(1.0), "~1.0 m")
    }

    func testNoNumberIsNotADistance() {
        XCTAssertNil(UWBFindDistance.copy(nil))
        XCTAssertNil(UWBFindDistance.copy(.nan))
        XCTAssertNil(UWBFindDistance.copy(.infinity))
        XCTAssertNil(UWBFindDistance.copy(-1))
    }

    // MARK: - Old samples stay visible, with their age

    func testAFreshSampleCarriesNoAgeSuffix() {
        XCTAssertEqual(UWBFindDistance.copy(2.34, ageSeconds: 0), "~2.3 m")
        XCTAssertEqual(UWBFindDistance.copy(2.34, ageSeconds: 1.9), "~2.3 m")
    }

    /// The window boundary is shared with `PrecisionRanging.estimate(for:)` (`age < window` = fresh), so exactly at
    /// the window the copy already says how old it is and the radar already refuses it.
    func testAtTheWindowTheSampleIsOldOnBothSides() {
        XCTAssertEqual(UWBFindDistance.copy(2.34, ageSeconds: UWBFindDistance.staleAfterSeconds),
                       "~2.3 m · 2 s old")
        XCTAssertTrue(UWBFindDistance.isStale(ageSeconds: UWBFindDistance.staleAfterSeconds))
        let sample = PrecisionSample(observation: PrecisionObservation(meters: 2.34, direction: nil),
                                     ageSeconds: UWBFindDistance.staleAfterSeconds)
        XCTAssertTrue(sample.isStale(staleAfter: UWBFindDistance.staleAfterSeconds))
        XCTAssertFalse(UWBFindDistance.isStale(ageSeconds: 1.99))
    }

    func testAStaleSampleKeepsTheNumberAndSaysHowOldItIs() {
        // The 2 s blank this task removes: the number must still be there, with the age, not an empty string and not
        // an invented fresh-looking value.
        let text = UWBFindDistance.copy(2.34, ageSeconds: 6.4)
        XCTAssertEqual(text, "~2.3 m · 6 s old")
        XCTAssertTrue(text!.hasPrefix("~2.3 m"), "the measurement survives the gap")
        XCTAssertFalse(text!.contains("2.34"))
    }

    func testAnUnknownAgeIsNotEvidenceOfAnOldSample() {
        XCTAssertEqual(UWBFindDistance.copy(2.34, ageSeconds: nil), "~2.3 m")
        XCTAssertEqual(UWBFindDistance.copy(2.34, ageSeconds: .nan), "~2.3 m")
        XCTAssertFalse(UWBFindDistance.isStale(ageSeconds: nil, staleAfter: 2))
        XCTAssertFalse(UWBFindDistance.isStale(ageSeconds: 3, staleAfter: .nan))
    }

    func testTheStalenessBoundaryIsInclusive() {
        XCTAssertTrue(UWBFindDistance.isStale(ageSeconds: 2, staleAfter: 2))
        XCTAssertFalse(UWBFindDistance.isStale(ageSeconds: 1.999, staleAfter: 2))
        XCTAssertTrue(UWBFindDistance.isStale(ageSeconds: 2.01, staleAfter: 2))
    }

    /// The session's own rule must agree with the copy's rule, or Find would print "6 s old" for a sample the ranging
    /// layer still calls fresh (or the reverse).
    func testTheSessionAndTheCopyShareOneStalenessRule() {
        for age in [0.0, 1.99, 2.0, 2.5, 10.0] {
            let observation = PrecisionObservation(meters: 2.34, direction: nil)
            let sample = PrecisionSample(observation: observation, ageSeconds: age)
            XCTAssertEqual(sample.isStale(staleAfter: UWBFindDistance.staleAfterSeconds),
                           UWBFindDistance.isStale(ageSeconds: age),
                           "disagreement at \(age) s")
        }
    }

    // MARK: - rssiOverride honesty (item 3)

    /// A measured UWB row is not an RSSI estimate, so it must not carry the flag that means "this is an RSSI bound".
    func testAMeasuredUWBRowIsNotRSSI() {
        XCTAssertFalse(DistanceProvenance.uwb.rssiOverride)
        XCTAssertFalse(DistanceProvenance.gps.rssiOverride)
        XCTAssertTrue(DistanceProvenance.rssi.rssiOverride)
        XCTAssertFalse(DistanceProvenance.uwb.isRSSIDerived)
        XCTAssertTrue(DistanceProvenance.rssi.isRSSIDerived)
    }

    /// The consequence the flag has in `FindCompass.step`: a point whose bearing was lost may hold the arrow across a
    /// gap only when the distance was measured. A *measured UWB* row therefore holds — which is what a real UWB fix
    /// lost while `UWBFindFeed.plot` set `rssiOverride: true` on it.
    func testAMeasuredUWBPointHoldsTheArrowAndAnRSSIPointDoesNot() {
        XCTAssertTrue(UWBFindDistance.canHoldArrow(isPoint: true, headingUsable: true,
                                                  distanceCameFromRSSI: DistanceProvenance.uwb.rssiOverride),
                      "a measured UWB fix must keep its hold")
        XCTAssertTrue(UWBFindDistance.canHoldArrow(isPoint: true, headingUsable: true,
                                                  distanceCameFromRSSI: DistanceProvenance.gps.rssiOverride))
        XCTAssertFalse(UWBFindDistance.canHoldArrow(isPoint: true, headingUsable: true,
                                                    distanceCameFromRSSI: DistanceProvenance.rssi.rssiOverride),
                       "an RSSI bound may never hold an arrow")
        XCTAssertFalse(UWBFindDistance.canHoldArrow(isPoint: false, headingUsable: true,
                                                    distanceCameFromRSSI: DistanceProvenance.uwb.rssiOverride),
                       "a list row is not a point")
        XCTAssertFalse(UWBFindDistance.canHoldArrow(isPoint: true, headingUsable: false,
                                                    distanceCameFromRSSI: DistanceProvenance.uwb.rssiOverride),
                       "no usable compass means no hold (REQ-1)")
    }

    /// The sigma itself is untouched: it still lives in `UWBBearingSigma` and still gates the arrow through
    /// `FindCompass.maxWedgeDeg`. Those assertions need `UWBFindFeed`/`FindCompass`, which pull `Radar6` → `Radar3` and
    /// therefore cannot compile on this Linux lane; they are in the Xcode suite instead
    /// (`UWBFindTokenTests.testAMeasuredUWBPlotCarriesNoSigmaInUserCopyAndKeepsTheWedge`).
    ///
    /// What this lane can pin is the copy side of that contract: no sigma reaches the user, whatever the maths says.
    func testTheUserCopyNeverCarriesTheSigmaWhateverTheDistance() {
        for meters in [0.4, 1.0, 2.34, 3.25, 24.96] {
            for age in [0.0, 1.0, 9.0] {
                let text = UWBFindDistance.copy(meters, ageSeconds: age)
                XCTAssertNotNil(text)
                XCTAssertFalse(text!.contains("±"))
                XCTAssertFalse(text!.contains("+/-"))
                XCTAssertFalse(text!.contains("°"))
                XCTAssertFalse(text!.lowercased().contains("sigma"))
                XCTAssertFalse(text!.lowercased().contains("halo"))
            }
        }
    }

    // MARK: - The plot Find is handed (real `UWBFindFeed` + real `FindCompass`)

    /// A measured UWB row reaches `FindCompass` with the number attached and **without** the RSSI flag.
    func testAMeasuredUWBPlotCarriesTheNumberAndIsNotAnRSSIRow() throws {
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 2.34, bearingSigmaDeg: 6))
        XCTAssertFalse(plot.rssiOverride, "a measured UWB row is not an RSSI estimate")
        XCTAssertEqual(plot.measuredText, "~2.3 m", "the lead's user copy: metres, one decimal, no sigma")
        XCTAssertTrue(plot.bearingKnown)
        XCTAssertEqual(plot.label, "2 m", "the internal label is unchanged")

        let out = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: FindCompass.State(), now: 100)
        XCTAssertEqual(out.measuredText, "~2.3 m", "the measured number survives the compass tick")
        XCTAssertEqual(out.distanceText, "~2 m", "the frozen #9044 band copy is untouched next to it")
    }

    /// The 2 s blank this task removes, at the level that matters: the plot still has the distance and says how old it
    /// is, while the bearing — the part that would be a lie — is dropped.
    func testAStaleUWBPlotKeepsTheDistanceAndDropsOnlyTheBearing() throws {
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 2.34, bearingSigmaDeg: 6, ageSeconds: 6.2))
        XCTAssertFalse(plot.bearingKnown, "an old angle may not point")
        XCTAssertEqual(plot.distanceM, 2.34, "…but the measurement is still there")
        XCTAssertEqual(plot.measuredText, "~2.3 m · 6 s old")
        XCTAssertFalse(plot.measuredText!.contains("±"))

        let out = FindCompass.step(plot: plot, headingDeg: 0, headingAccuracyDeg: 5, prev: FindCompass.State(), now: 100)
        XCTAssertEqual(out.mode, .lookAround)
        XCTAssertEqual(out.measuredText, "~2.3 m · 6 s old", "a gap shows an old number, not a blank")
    }

    /// A fresh plot carries no age suffix at all — the number is stated plainly while it is live.
    func testAFreshUWBPlotStatesTheNumberWithoutAnAge() throws {
        let plot = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 2.34, bearingSigmaDeg: 6, ageSeconds: 0.4))
        XCTAssertTrue(plot.bearingKnown)
        XCTAssertEqual(plot.measuredText, "~2.3 m")
    }

    /// Item 3 end to end, on the real `FindCompass.step`: a measured UWB point that loses its bearing keeps the arrow
    /// for `arrowExitSec`, and the identical loss on an RSSI-derived row does not.
    func testAMeasuredUWBPointHoldsTheArrowAcrossAGapAndAnRSSIPointDoesNot() throws {
        let live = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: 90, distanceM: 2.34, bearingSigmaDeg: 6))

        // Two good ticks: the arrow enters (FIND-COMPASS `arrowEnterTicks`).
        var state = FindCompass.State()
        for tick in 100...101 {
            let out = FindCompass.step(plot: live, headingDeg: 0, headingAccuracyDeg: 5, prev: state,
                                       now: Double(tick))
            state = out.state
        }
        XCTAssertEqual(state.mode, .arrow)

        // The bearing goes away but the distance stays (a stale sample). A measured row holds.
        let stale = try XCTUnwrap(UWBFindFeed.plot(bearingDeg: .nan, distanceM: 2.34, bearingSigmaDeg: 6,
                                                   ageSeconds: 3))
        XCTAssertFalse(stale.rssiOverride)
        XCTAssertFalse(stale.bearingKnown)
        let held = FindCompass.step(plot: stale, headingDeg: 10, headingAccuracyDeg: 5, prev: state, now: 102)
        XCTAssertEqual(held.mode, .arrow, "a measured UWB fix must keep its hold (REQ-1..3)")
        XCTAssertNotNil(held.arrowDeg)
        XCTAssertEqual(held.measuredText, "~2.3 m · 3 s old")

        // The same loss, but the distance came from RSSI: no hold, and the screen goes to look-around.
        let rssiRow = FindCompass.PlotInput(kind: .point, bearingDeg: .nan, bearingKnown: false, distanceM: 2.34,
                                            haloM: 0.5, label: "~2 m",
                                            rssiOverride: DistanceProvenance.rssi.rssiOverride, trueDistanceM: 2.34)
        let notHeld = FindCompass.step(plot: rssiRow, headingDeg: 10, headingAccuracyDeg: 5, prev: state, now: 102)
        XCTAssertEqual(notHeld.mode, .lookAround, "an RSSI bound may never hold an arrow")
    }

    /// The sigma is still a number in the internal wedge maths — it just never reaches the user.
    func testTheSigmaStillFeedsTheInternalWedge() {
        let halo = UWBFindFeed.haloMeters(distanceM: 2.34, bearingSigmaDeg: 10)
        XCTAssertEqual(halo, 2.34 * tan(10 * .pi / 180), accuracy: 1e-9)
        XCTAssertGreaterThan(halo, 0.4)
        // A near-overhead peer reports 90°, which `haloMeters` clamps to 88° — the wedge is then wide enough that
        // `FindCompass.maxWedgeDeg` refuses the arrow. Internal gate, never printed.
        XCTAssertEqual(UWBFindFeed.haloMeters(distanceM: 2.34, bearingSigmaDeg: 90),
                       2.34 * tan(88 * .pi / 180), accuracy: 1e-9)
        XCTAssertGreaterThan(FindCompass.wedgeDeg(try? XCTUnwrap(UWBFindFeed.plot(bearingDeg: 0, distanceM: 2.34,
                                                                                  bearingSigmaDeg: 90))) ?? 0,
                             FindCompass.maxWedgeDeg)
    }

    // MARK: - Preference (item: UWB over GPS/RSSI)

    func testALiveUWBFixWinsOverAGPSOrRSSIPlotForTheSameFriend() {
        XCTAssertEqual(UWBFindSource.preferred(uwb: true, gps: true, rssi: true), .uwb)
        XCTAssertEqual(UWBFindSource.preferred(uwb: true, gps: false, rssi: true), .uwb)
        XCTAssertEqual(UWBFindSource.preferred(uwb: false, gps: true, rssi: true), .gps,
                       "with no UWB fix the video-GPS plot still wins over RSSI (unchanged behaviour)")
        XCTAssertEqual(UWBFindSource.preferred(uwb: false, gps: false, rssi: true), .rssi)
        XCTAssertNil(UWBFindSource.preferred(uwb: false, gps: false, rssi: false),
                     "nothing to draw: Find shows its not-nearby copy")
    }

    /// The order is total and stable: UWB > GPS > RSSI, for every combination.
    func testTheSourceOrderIsTotal() {
        var seen: [UWBFindSource] = []
        for uwb in [true, false] {
            for gps in [true, false] {
                for rssi in [true, false] {
                    if let source = UWBFindSource.preferred(uwb: uwb, gps: gps, rssi: rssi), !seen.contains(source) {
                        seen.append(source)
                    }
                }
            }
        }
        XCTAssertEqual(seen, [.uwb, .gps, .rssi])
    }

    // MARK: - FIND-UWB-DISTANCE: the main Find number is the raw UWB distance

    func testTheMainFindDistanceIsTheRawUWBRangeInWholeMetresAndCentimetresUnderOne() {
        XCTAssertEqual(UWBFindDistance.display(2.34), "2 m")
        XCTAssertEqual(UWBFindDistance.display(2.5), "3 m")
        XCTAssertEqual(UWBFindDistance.display(1.0), "1 m")
        XCTAssertEqual(UWBFindDistance.display(0.85), "0.85 m")
        XCTAssertEqual(UWBFindDistance.display(0.07), "0.07 m")
        XCTAssertEqual(UWBFindDistance.display(12.4, ageSeconds: 6.4), "12 m · 6 s old")
        XCTAssertNil(UWBFindDistance.display(nil))
        XCTAssertNil(UWBFindDistance.display(.nan))
        XCTAssertNil(UWBFindDistance.display(-1))
    }

    // MARK: - REVIEW find-uwb-distance (cross-model review, glm): the seams the branch's one test does not pin

    /// RED today: a raw range in [0.995, 1.0) is under a metre, so it takes the two-decimal path — and `%.2f`
    /// rounds its centimetres up to `1.00 m`. That is a SECOND rendering of one metre: the whole-metre rule
    /// already owns the figure and prints `1 m`. A user walking the last centimetres sees three formats in
    /// ~1 cm of travel: `0.99 m` → `1.00 m` → `1 m` (probe run, swift 6.3.2: display(0.995)=="0.99 m",
    /// display(0.996)=="1.00 m", display(1.004)=="1 m").
    ///
    /// This test pins the seam, not the fix: either clamp the sub-metre path (`0.99 m`) or hand the value to
    /// the whole-metre rule (`1 m`) — but a two-decimal `1.00 m` is unruled and must go.
    func testTheSubMetrePathNeverInventsASecondWholeMetreFormat() {
        for meters in [0.995, 0.996, 0.999, 0.9999] {
            XCTAssertNotEqual(UWBFindDistance.display(meters), "1.00 m",
                              "raw \(meters) m renders a two-decimal whole metre the rule prints as '1 m'")
        }
    }

    /// RED today: `display` guards against negative/NaN/infinite but not against a huge FINITE "range".
    /// `display(1e18)` prints a 19-digit figure ("1000000000000000000 m", probe-verified), and `display(1e20)`
    /// — still finite, still positive — TRAPS the process at `Int(meters.rounded())` (SIGILL, exit 132,
    /// probe-verified; the same seam exists in `UWBFindFeed.plot`'s label on the base branch). A garbage
    /// `NINearbyObject.distance` (a Float, so up to ~3.4e38) would kill the Find screen instead of falling
    /// back to the bands. Pin: past a sane cap the range is not a range — nil, exactly like negative/NaN.
    func testARangeBeyondAnySaneCapIsNotARange() {
        XCTAssertNil(UWBFindDistance.display(1e18),
                     "a 1e18 m 'distance' is the same class of garbage as NaN, and must not print 19 digits")
    }

    /// GREEN pins for the seams the review was asked about, so they stay deliberate:
    /// 9.99 m and 10 m land on the same whole metre; zero is a number now (the old copy said "Close by");
    /// +inf is refused like NaN; the age suffix switches on at exactly `staleAfterSeconds` and counts whole
    /// floored seconds, however large.
    func testReviewBoundariesStayDeliberate() {
        XCTAssertEqual(UWBFindDistance.display(9.99), "10 m")
        XCTAssertEqual(UWBFindDistance.display(9.5), "10 m")
        XCTAssertEqual(UWBFindDistance.display(10.0), "10 m")
        XCTAssertEqual(UWBFindDistance.display(0.0), "0.00 m")
        XCTAssertEqual(UWBFindDistance.display(0.99), "0.99 m")
        XCTAssertEqual(UWBFindDistance.display(1.004), "1 m")
        XCTAssertNil(UWBFindDistance.display(.infinity))
        XCTAssertEqual(UWBFindDistance.display(12.4, ageSeconds: 1.999), "12 m")
        XCTAssertEqual(UWBFindDistance.display(12.4, ageSeconds: UWBFindDistance.staleAfterSeconds),
                       "12 m · 2 s old")
        // No minutes, no cap on the wording: an hour-quiet session says so in seconds.
        XCTAssertEqual(UWBFindDistance.display(5.0, ageSeconds: 3599), "5 m · 3599 s old")
        // The main number is a NUMBER: never the tilde form, never a band word, whatever the distance.
        for meters in [0.0, 0.4, 0.99, 1.0, 2.34, 9.99, 24.96] {
            let text = UWBFindDistance.display(meters, ageSeconds: 3.0)
            XCTAssertNotNil(text)
            XCTAssertFalse(text!.contains("~"), "the main number is the raw range, not the approximate copy")
            XCTAssertFalse(text!.contains("Close by"))
            XCTAssertFalse(text!.lowercased().contains("nearby"))
            XCTAssertFalse(text!.contains("±") || text!.contains("°") || text!.lowercased().contains("sigma"))
        }
    }
}
