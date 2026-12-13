import Foundation
import XCTest
@testable import LinkUp

/// UWB-DIRECTION-ALGO (task 563ada23): replays `core/ranging/traces/velocity_bearing_vectors.json` through the
/// Swift port, and drives `RangeRateBearingTracker` over a synthesised walk.
///
/// The vector file is shared with `core/ranging/velocity_bearing.test.mjs`. Both ports read the same cases, so
/// the JS module and this port cannot disagree without one of them going red — which is the only way a Swift
/// transcription of a numeric algorithm stays honest after the first reviewer stops looking at it.
///
/// The inputs are not invented: each one was captured from `tools/ranging/velocity_bearing_sim.mjs`
/// `buildObservation()` on a real scenario in its library, with the scenario, seed and noise recorded per case.
final class RangeRateBearingTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/ranging/traces/velocity_bearing_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    private func velocitySamples(_ v: Any?) -> [RangeRateBearing.VelocitySample] {
        guard let rows = v as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let t = num(row["t"]), let x = num(row["x"]), let y = num(row["y"]) else { return nil }
            return RangeRateBearing.VelocitySample(t: t, x: x, y: y, sigmaMps: num(row["sigmaMps"]) ?? 0)
        }
    }

    private func input(_ raw: [String: Any]) -> RangeRateBearing.Input {
        let ranges = (raw["ranges"] as? [[String: Any]] ?? []).compactMap { row -> RangeRateBearing.RangeSample? in
            guard let t = num(row["t"]), let rho = num(row["rho"]) else { return nil }
            return RangeRateBearing.RangeSample(t: t, rho: rho)
        }
        // `peerVel: null` is the neutral case: the peer did not send a velocity and is declared stationary.
        let peerVel: [RangeRateBearing.VelocitySample]? = (raw["peerVel"] is NSNull) ? nil : velocitySamples(raw["peerVel"])
        let native: RangeRateBearing.NativeDirection?
        if let n = raw["native"] as? [String: Any], let bearing = num(n["bearingDeg"]), let sigma = num(n["sigmaDeg"]) {
            native = RangeRateBearing.NativeDirection(bearingDeg: bearing, sigmaDeg: sigma)
        } else {
            native = nil
        }
        let ranging: RangeRateBearing.Ranging?
        if let r = raw["ranging"] as? [String: Any], let sigma = num(r["sigmaRangeM"]) {
            ranging = RangeRateBearing.Ranging(source: r["source"] as? String ?? "uwb", sigmaRangeM: sigma)
        } else {
            ranging = nil
        }
        let clock: RangeRateBearing.Clock?
        if let c = raw["clock"] as? [String: Any], let bound = num(c["boundMs"]) {
            clock = RangeRateBearing.Clock(offsetMs: num(c["offsetMs"]) ?? 0, boundMs: bound)
        } else {
            clock = nil
        }
        return RangeRateBearing.Input(
            ranges: ranges,
            selfVel: velocitySamples(raw["selfVel"]),
            peerVel: peerVel,
            window: (raw["window"] as? NSNumber)?.intValue ?? 3,
            selfSigmaMps: num(raw["selfSigmaMps"]) ?? 0.08,
            peerStationarySigmaMps: num(raw["peerStationarySigmaMps"]) ?? 0.3,
            native: native,
            ranging: ranging,
            clock: clock
        )
    }

    /// Every committed case reproduces its expected result. 1e-6 is the tolerance a Double transcription can
    /// promise; the JS side asserts exact equality with its own nine-decimal rounding.
    func testEveryCaseReproducesItsExpectedResult() throws {
        let cases = try XCTUnwrap(vectors()["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 20, "the captured case set is missing")
        for entry in cases {
            let id = entry["id"] as? String ?? "?"
            let raw = try XCTUnwrap(entry["input"] as? [String: Any], id)
            let expected = try XCTUnwrap(entry["expected"] as? [String: Any], id)
            let out = RangeRateBearing.solve(input(raw))

            XCTAssertEqual(out.verdict.rawValue, expected["verdict"] as? String, "\(id): verdict")
            XCTAssertEqual(out.reason, expected["reason"] as? String ?? "", "\(id): reason")
            XCTAssertEqual(out.source.rawValue, expected["source"] as? String, "\(id): source")
            XCTAssertEqual(out.nPairs, (expected["nPairs"] as? NSNumber)?.intValue ?? -1, "\(id): nPairs")

            if let want = num(expected["bearingDeg"]) {
                XCTAssertNotNil(out.bearingDeg, "\(id): expected a bearing")
                XCTAssertEqual(out.bearingDeg ?? .nan, want, accuracy: 1e-6, "\(id): bearingDeg")
            } else {
                XCTAssertNil(out.bearingDeg, "\(id): a refusal must not carry a bearing")
            }
            if let want = num(expected["sigmaDeg"]) {
                XCTAssertNotNil(out.sigmaDeg, "\(id): expected a sigma")
                XCTAssertEqual(out.sigmaDeg ?? .nan, want, accuracy: 1e-6, "\(id): sigmaDeg")
            } else {
                XCTAssertNil(out.sigmaDeg, "\(id): a refusal must not carry a sigma")
            }
            let refusals = try XCTUnwrap(expected["refusals"] as? [String: Any], id)
            XCTAssertEqual(out.refusals.native, refusals["native"] as? String ?? "", "\(id): native refusal")
            XCTAssertEqual(out.refusals.velocity, refusals["velocity"] as? String ?? "", "\(id): velocity refusal")
        }
    }

    /// A refusal is a refusal: no bearing, no sigma, no source, and a reason that is always non-empty.
    func testNoRefusalCarriesABearingAndEveryRefusalSaysWhy() throws {
        let cases = try XCTUnwrap(vectors()["cases"] as? [[String: Any]])
        var refusals = 0
        for entry in cases {
            let id = entry["id"] as? String ?? "?"
            let raw = try XCTUnwrap(entry["input"] as? [String: Any], id)
            let out = RangeRateBearing.solve(input(raw))
            if out.verdict == .ok {
                XCTAssertNotNil(out.bearingDeg, "\(id): ok without a bearing")
                XCTAssertLessThanOrEqual(out.sigmaDeg ?? .infinity, RangeRateBearing.maxSigmaDeg, "\(id): past the sigma gate")
            } else {
                refusals += 1
                XCTAssertNil(out.bearingDeg, "\(id): refusal carried a bearing")
                XCTAssertNil(out.sigmaDeg, "\(id): refusal carried a sigma")
                XCTAssertEqual(out.source, .none, "\(id): refusal named a source")
                XCTAssertFalse(out.reason.isEmpty, "\(id): refusal without a reason")
            }
        }
        XCTAssertGreaterThanOrEqual(refusals, 8, "the refusal set is not covered")
    }

    /// The four degeneracies the task names, plus the rest of the ladder, are all reachable.
    func testTheWholeRefusalSetIsReachable() throws {
        let cases = try XCTUnwrap(vectors()["cases"] as? [[String: Any]])
        var reasons = Set<String>()
        for entry in cases {
            guard let raw = entry["input"] as? [String: Any],
                  let expected = entry["expected"] as? [String: Any],
                  expected["verdict"] as? String == "refuse" else { continue }
            reasons.insert(expected["reason"] as? String ?? "")
        }
        for required in ["peer_stationary", "co_walking", "mirror_ambiguous", "clock_offset_unbounded",
                         "clock_offset_exceeded", "ranging_too_coarse", "uncertain", "bad_window"] {
            XCTAssertTrue(reasons.contains(required), "no case exercises \(required)")
        }
    }

    /// A native direction is preferred only while its own sigma is inside the wedge gate — the field-of-view-edge
    /// case that this task exists for is `sigmaDeg > 25`, not "no direction at all".
    func testNativeDirectionWinsOnlyInsideTheWedgeGate() {
        let usable = RangeRateBearing.solve(RangeRateBearing.Input(
            ranges: [], selfVel: [], native: .init(bearingDeg: 12.5, sigmaDeg: 25),
            ranging: .init(sigmaRangeM: 0.05), clock: .init(boundMs: 10)
        ))
        XCTAssertEqual(usable.verdict, .ok)
        XCTAssertEqual(usable.source, .native)
        XCTAssertEqual(usable.bearingDeg ?? .nan, 12.5, accuracy: 1e-12)

        let notUsable = RangeRateBearing.solve(RangeRateBearing.Input(
            ranges: [], selfVel: [], native: .init(bearingDeg: 12.5, sigmaDeg: 25.1),
            ranging: .init(sigmaRangeM: 0.05), clock: .init(boundMs: 10)
        ))
        XCTAssertEqual(notUsable.verdict, .refuse, "a 25.1 deg native direction must not be drawn")
        XCTAssertEqual(notUsable.refusals.native, "native_uncertain")
    }

    /// The gates refuse for their own stated reasons.
    func testGatesRefuseForTheStatedReasons() {
        XCTAssertEqual(RangeRateBearing.clockGate(nil), "clock_offset_unbounded",
                       "a missing clock bound is a refusal, never a default of zero")
        XCTAssertEqual(RangeRateBearing.clockGate(.init(boundMs: 51)), "clock_offset_unbounded")
        XCTAssertEqual(RangeRateBearing.clockGate(.init(boundMs: 50)), "")
        XCTAssertEqual(RangeRateBearing.clockGate(.init(offsetMs: 120, boundMs: 40)), "clock_offset_exceeded")
        XCTAssertEqual(RangeRateBearing.clockGate(.init(offsetMs: -120, boundMs: 40)), "clock_offset_exceeded")

        XCTAssertEqual(RangeRateBearing.rangingGate(nil), "", "absent means the caller vouches for its ranges")
        XCTAssertEqual(RangeRateBearing.rangingGate(.init(sigmaRangeM: 1.0)), "")
        XCTAssertEqual(RangeRateBearing.rangingGate(.init(sigmaRangeM: 1.5)), "ranging_too_coarse")
        XCTAssertEqual(RangeRateBearing.rangingGate(.init(sigmaRangeM: .nan)), "ranging_too_coarse")
    }

    /// THE INTEGRATION: drive the tracker over a walk the solver is known to resolve — the friend stands still
    /// 5 m north, the walker goes 4 m north and turns 4 m east, at 1.3 m/s, 4 Hz. This exercises exactly what the
    /// Find screen does: one range sample plus the walker's own velocity per UWB update.
    @MainActor
    func testTrackerRecoversABearingWithoutANativeDirection() {
        let tracker = RangeRateBearingTracker(clock: { 0 }, peerStationarySigmaMps: 0.3)
        var now = 0.0
        let dt = 0.25
        let speed = 1.3
        let peer = (x: 0.0, y: 5.0)
        var selfPos = (x: 0.0, y: 0.0)
        var steps = 0
        while steps < 40 {
            // Walk north for 4 m, then east for 4 m.
            let heading = (selfPos.y < 4.0) ? 0.0 : 90.0
            let rad = heading * Double.pi / 180
            let vx = speed * sin(rad)
            let vy = speed * cos(rad)
            let range = ((peer.x - selfPos.x) * (peer.x - selfPos.x) + (peer.y - selfPos.y) * (peer.y - selfPos.y)).squareRoot()
            tracker.note(rangeMeters: range, velocity: (x: vx, y: vy), at: now)
            now += dt
            selfPos = (x: selfPos.x + vx * dt, y: selfPos.y + vy * dt)
            steps += 1
            if selfPos.y >= 4.0 && selfPos.x >= 3.9 { break }
        }

        let outcome = tracker.outcome
        XCTAssertNotNil(outcome, "the tracker never solved")
        let recovered = tracker.bearing(now: now)
        XCTAssertNotNil(recovered, "no bearing after an L-shaped walk past a stationary peer: \(String(describing: outcome))")
        if let recovered {
            // The peer is due north-east of the middle of the walk, so the bearing is a real number in [0, 360).
            XCTAssertTrue(recovered.bearingDeg.isFinite)
            XCTAssertGreaterThanOrEqual(recovered.bearingDeg, 0)
            XCTAssertLessThan(recovered.bearingDeg, 360)
            XCTAssertLessThanOrEqual(recovered.sigmaDeg, RangeRateBearing.maxSigmaDeg)
        }
    }

    /// The tracker refuses instead of inventing motion when it has no velocity source at all, which is the state a
    /// phone without motion permission is in.
    @MainActor
    func testTrackerRefusesWhenItHasNoSelfVelocity() {
        let tracker = RangeRateBearingTracker(clock: { 0 })
        var now = 0.0
        for _ in 0..<12 {
            tracker.note(rangeMeters: 5.0, velocity: nil, at: now)
            now += 0.25
        }
        XCTAssertNil(tracker.bearing(now: now), "a tracker with no velocity source must not draw an arrow")
    }

    /// Every feature that changes what a user sees is behind a default-OFF key.
    func testFeatureFlagDefaultsOff() {
        let suite = "linkup.tests.rangerate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(RangeRateBearingPolicy.enabledDefaultsKey, "linkup.uwbRangeRateBearing.v1")
        XCTAssertFalse(RangeRateBearingPolicy.isEnabled(in: defaults))
        defaults.set(true, forKey: RangeRateBearingPolicy.enabledDefaultsKey)
        XCTAssertTrue(RangeRateBearingPolicy.isEnabled(in: defaults))
    }
}
