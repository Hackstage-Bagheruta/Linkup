import Foundation
import XCTest
@testable import LinkUp

/// FIND-COMPASS (a72003be): replays core/radar/traces/compass_vectors.json (core/radar/compass.mjs
/// `findCompassState`) against `FindCompass.step` — every single-tick case (prevState from the file) and every
/// sequence (state threaded tick to tick from `newCompassState()`), plus the contract constants.
final class FindCompassVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/compass_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    private func plot(_ v: Any?) throws -> FindCompass.PlotInput? {
        guard let p = v as? [String: Any] else { return nil }
        let kind = try XCTUnwrap(FindCompass.PlotInput.Kind(rawValue: p["kind"] as? String ?? ""), "\(p)")
        return FindCompass.PlotInput(
            kind: kind,
            bearingDeg: num(p["bearingDeg"]) ?? .nan,
            bearingKnown: (p["bearingKnown"] as? Bool) == true,
            distanceM: num(p["distanceM"]),
            haloM: num(p["haloM"]),
            label: p["label"] as? String,
            rssiOverride: (p["rssiOverride"] as? Bool) == true,
            trueDistanceM: num(p["trueDistanceM"])
        )
    }

    private func state(_ v: Any?) throws -> FindCompass.State {
        guard let s = v as? [String: Any] else { return FindCompass.State() }
        let mode = try XCTUnwrap(FindCompass.Mode(rawValue: s["mode"] as? String ?? "no_data"), "\(s)")
        return FindCompass.State(mode: mode, knownStreak: (s["knownStreak"] as? NSNumber)?.intValue ?? 0,
                                 lastKnownAt: num(s["lastKnownAt"]), lastBearingDeg: num(s["lastBearingDeg"]))
    }

    private func near(_ got: Double?, _ want: Double?, _ tol: Double, _ what: String) {
        guard let want else { return XCTAssertNil(got, what) }
        guard let got else { return XCTFail("\(what): expected \(want), got nil") }
        XCTAssertEqual(got, want, accuracy: tol, what)
    }

    private func run(_ input: [String: Any], prev: FindCompass.State) throws -> FindCompass.Output {
        FindCompass.step(plot: try plot(input["plot"]), headingDeg: num(input["headingDeg"]),
                         headingAccuracyDeg: num(input["headingAccuracyDeg"]), prev: prev,
                         now: num(input["now"]) ?? 0)
    }

    private func check(_ got: FindCompass.Output, _ want: [String: Any], _ tol: Double, _ id: String) throws {
        XCTAssertEqual(got.mode.rawValue, want["mode"] as? String, "\(id).mode")
        near(got.arrowDeg, num(want["arrowDeg"]), tol, "\(id).arrowDeg")
        XCTAssertEqual(got.label, want["label"] as? String, "\(id).label")
        near(got.precisionM, num(want["precisionM"]), tol, "\(id).precisionM")
        XCTAssertEqual(got.distanceText, want["distanceText"] as? String, "\(id).distanceText")
        near(got.wedgeDeg, num(want["wedgeDeg"]), tol, "\(id).wedgeDeg")
        // Contract invariants: arrowDeg exists exactly in arrow mode, in [0, 360); mode == state.mode.
        XCTAssertEqual(got.arrowDeg != nil, got.mode == .arrow, "\(id): arrowDeg iff arrow")
        if let a = got.arrowDeg { XCTAssertTrue(a >= 0 && a < 360, "\(id): arrowDeg \(a)") }
        XCTAssertEqual(got.state.mode, got.mode, "\(id): state.mode")
        if let s = want["state"] {
            let ws = try state(s)
            XCTAssertEqual(got.state.mode, ws.mode, "\(id).state.mode")
            XCTAssertEqual(got.state.knownStreak, ws.knownStreak, "\(id).state.knownStreak")
            near(got.state.lastKnownAt, ws.lastKnownAt, tol, "\(id).state.lastKnownAt")
            near(got.state.lastBearingDeg, ws.lastBearingDeg, tol, "\(id).state.lastBearingDeg")
        }
    }

    func testConstants() throws {
        let c = try XCTUnwrap(try vectors()["constants"] as? [String: Any])
        XCTAssertEqual((c["arrowEnterTicks"] as? NSNumber)?.intValue, FindCompass.arrowEnterTicks)
        XCTAssertEqual(num(c["arrowExitSec"]), FindCompass.arrowExitSec)
        XCTAssertEqual(num(c["maxHeadingAccuracyDeg"]), FindCompass.maxHeadingAccuracyDeg)
        XCTAssertEqual(FindCompass.Mode.allCases.map(\.rawValue), ["arrow", "look_around", "no_data"])
    }

    /// #9044 bands group: distance copy + wedge per plot, and three Find ticks around the 25° wedge gate.
    func testBandVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let bands = try XCTUnwrap(v["bands"] as? [String: Any])
        let text = try XCTUnwrap(bands["text"] as? [[String: Any]])
        let ticks = try XCTUnwrap(bands["ticks"] as? [[String: Any]])
        XCTAssertEqual(text.count, 9)
        XCTAssertEqual(ticks.count, 3)
        for c in text {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any], id)
            let want = try XCTUnwrap(c["expected"] as? [String: Any], id)
            let p = try plot(input["plot"])
            XCTAssertEqual(FindCompass.distanceText(p), want["distanceText"] as? String, "\(id).distanceText")
            near(FindCompass.wedgeDeg(p), num(want["wedgeDeg"]), tol, "\(id).wedgeDeg")
            if p?.kind == .point { XCTAssertNotEqual(FindCompass.distanceText(p), "close by", id) }
        }
        for c in ticks {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any], id)
            let want = try XCTUnwrap(c["expected"] as? [String: Any], id)
            let got = try run(input, prev: try state(input["prevState"]))
            XCTAssertEqual(got.mode.rawValue, want["mode"] as? String, "\(id).mode")
            near(got.arrowDeg, num(want["arrowDeg"]), tol, "\(id).arrowDeg")
            XCTAssertEqual(got.distanceText, want["distanceText"] as? String, "\(id).distanceText")
            near(got.wedgeDeg, num(want["wedgeDeg"]), tol, "\(id).wedgeDeg")
        }
        let c = try XCTUnwrap(v["constants"] as? [String: Any])
        XCTAssertEqual(num(c["maxWedgeDeg"]), FindCompass.maxWedgeDeg)
        XCTAssertEqual(num(c["bandRightHereM"]), FindCompass.bandRightHereM)
        XCTAssertEqual(num(c["bandNearbyM"]), FindCompass.bandNearbyM)
        XCTAssertEqual(num(c["bandSameAreaM"]), FindCompass.bandSameAreaM)
        XCTAssertEqual(num(c["poorHaloM"]), FindCompass.poorHaloM)
    }

    func testCaseVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 27)
        var replayed = 0
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any], id)
            let got = try run(input, prev: try state(input["prevState"]))
            try check(got, try XCTUnwrap(c["expected"] as? [String: Any], id), tol, id)
            replayed += 1
        }
        XCTAssertEqual(replayed, cases.count)
    }

    func testSequenceVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let sequences = try XCTUnwrap(v["sequences"] as? [[String: Any]])
        XCTAssertEqual(sequences.count, 4)
        var ticks = 0
        for s in sequences {
            let sid = s["id"] as? String ?? "?"
            var st = FindCompass.State()
            var modes: [FindCompass.Mode] = []
            for t in try XCTUnwrap(s["ticks"] as? [[String: Any]], sid) {
                let id = "\(sid)#\((t["tick"] as? NSNumber)?.intValue ?? -1)"
                let input = try XCTUnwrap(t["input"] as? [String: Any], id)
                // A tick may pin its own prevState; otherwise the state is threaded from the previous tick.
                let prev = input["prevState"] != nil ? try state(input["prevState"]) : st
                let got = try run(input, prev: prev)
                try check(got, try XCTUnwrap(t["expected"] as? [String: Any], id), tol, id)
                st = got.state
                modes.append(got.mode)
                ticks += 1
            }
            if sid == "boundary_flicker_does_not_flip_every_tick" {
                let flips = zip(modes, modes.dropFirst()).filter { $0 != $1 }.count
                XCTAssertLessThanOrEqual(flips, 1, "\(sid): \(modes)")
            }
        }
        XCTAssertGreaterThan(ticks, 0)
    }

    /// A fresh state cannot jump straight to an arrow (proves the enter hysteresis is read).
    func testFreshStateNeverJumpsToArrow() {
        let p = FindCompass.PlotInput(kind: .point, bearingDeg: 90, bearingKnown: true, distanceM: 40, haloM: 8, label: "40 m")
        let out = FindCompass.step(plot: p, headingDeg: 0, headingAccuracyDeg: 10, prev: FindCompass.State(), now: 1)
        XCTAssertEqual(out.mode, .lookAround)
        XCTAssertNil(out.arrowDeg)
    }

    /// Port glue: an r6 point maps verbatim; a Bluetooth-only row maps to the core list row.
    func testPlotInputMapping() {
        let r6 = Radar6.Plot(bearingDeg: 45, distanceM: 40, haloM: 8, precision: .precise, label: "40 m", bearingKnown: true)
        let p = FindCompass.PlotInput(point: r6)
        XCTAssertEqual(p.kind, .point)
        XCTAssertEqual(p.label, "40 m")
        XCTAssertEqual(p.haloM, 8)
        XCTAssertEqual(FindCompass.PlotInput.list(rssiDistanceM: 25).label, "Nearby, no direction (~25 m)")
        XCTAssertEqual(FindCompass.PlotInput.list(rssiDistanceM: 25).distanceM, 25)
        XCTAssertNil(FindCompass.PlotInput.list(rssiDistanceM: nil).distanceM)
        let none = FindCompass.step(plot: .list(rssiDistanceM: nil), headingDeg: 0, headingAccuracyDeg: 10)
        XCTAssertEqual(none.mode, .noData)
        XCTAssertEqual(none.label, "Nearby, no direction")
    }

    /// Between ticks the needle follows the live heading from the held ABSOLUTE bearing (REQ-4).
    func testLiveArrowFollowsHeading() {
        let out = FindCompass.Output(mode: .arrow, arrowDeg: 90, label: "40 m", precisionM: 8,
                                     state: FindCompass.State(mode: .arrow, knownStreak: 2, lastKnownAt: 1, lastBearingDeg: 90))
        XCTAssertEqual(FindCompass.liveArrowDeg(out, headingDeg: 90, headingAccuracyDeg: 10), 0)
        XCTAssertEqual(FindCompass.liveArrowDeg(out, headingDeg: 180, headingAccuracyDeg: nil), 270)
        var look = out
        look.mode = .lookAround
        XCTAssertNil(FindCompass.liveArrowDeg(look, headingDeg: 0, headingAccuracyDeg: 10))
    }

    // MARK: Review fix (REQ-1): a lost compass is never covered by the held / last tick angle

    private var arrowTick: FindCompass.Output {
        FindCompass.Output(mode: .arrow, arrowDeg: 90, label: "40 m", precisionM: 8,
                           state: FindCompass.State(mode: .arrow, knownStreak: 2, lastKnownAt: 1, lastBearingDeg: 90))
    }

    func testLiveArrowIsNilWhenHeadingMissing() {
        XCTAssertNil(FindCompass.liveArrowDeg(arrowTick, headingDeg: nil, headingAccuracyDeg: 10))
        XCTAssertNil(FindCompass.liveArrowDeg(arrowTick, headingDeg: .nan, headingAccuracyDeg: 10))
    }

    func testLiveArrowIsNilWhenCompassInaccurate() {
        XCTAssertNil(FindCompass.liveArrowDeg(arrowTick, headingDeg: 0, headingAccuracyDeg: 46))
        XCTAssertNil(FindCompass.liveArrowDeg(arrowTick, headingDeg: 0, headingAccuracyDeg: -1), "invalid CLHeading")
        XCTAssertEqual(FindCompass.liveArrowDeg(arrowTick, headingDeg: 0, headingAccuracyDeg: 45), 90, "45 is usable")
    }

    /// View-level state: an arrow tick with no heading (or a 46° compass) renders look_around — no find.arrow.
    func testScreenStateWithoutUsableHeadingIsLookAround() {
        XCTAssertEqual(FindCompass.screen(arrowTick, hasFriend: true, headingDeg: nil, headingAccuracyDeg: 10), .lookAround)
        XCTAssertEqual(FindCompass.screen(arrowTick, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 46), .lookAround)
        XCTAssertEqual(FindCompass.screen(arrowTick, hasFriend: true, headingDeg: 30, headingAccuracyDeg: 10), .arrow(deg: 60))
        XCTAssertEqual(FindCompass.screen(nil, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .lookAround)
        XCTAssertEqual(FindCompass.screen(nil, hasFriend: false, headingDeg: 0, headingAccuracyDeg: 10), .noData)
        var none = arrowTick
        none.mode = .noData
        none.arrowDeg = nil
        XCTAssertEqual(FindCompass.screen(none, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .noData)
    }

    /// End to end through `step` + `screen`: arrow entered, then the heading disappears → look_around at once
    /// (no hold), and the screen never draws an arrow for that tick.
    func testHeadingLossAfterArrowIsLookAroundOnScreen() {
        let p = FindCompass.PlotInput(kind: .point, bearingDeg: 90, bearingKnown: true, distanceM: 40, haloM: 8, label: "40 m")
        var st = FindCompass.State()
        var out = FindCompass.step(plot: p, headingDeg: 0, headingAccuracyDeg: 10, prev: st, now: 1000)
        st = out.state
        out = FindCompass.step(plot: p, headingDeg: 0, headingAccuracyDeg: 10, prev: st, now: 1001)
        XCTAssertEqual(out.mode, .arrow)
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .arrow(deg: 90))
        // Between ticks the heading goes away: the screen drops the arrow before the next tick.
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: nil, headingAccuracyDeg: nil), .lookAround)
        // Next tick with no heading: look_around immediately, no held angle.
        out = FindCompass.step(plot: p, headingDeg: nil, headingAccuracyDeg: 10, prev: out.state, now: 1002)
        XCTAssertEqual(out.mode, .lookAround)
        XCTAssertNil(out.arrowDeg)
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .lookAround)
    }
}
