import Foundation

/// UWB-GUIDED-TURN — turn detection (defect 2) and the guided copy (defect 3) for the Find screen.
///
/// # The defect this fixes
///
/// Find used to tell a walker "turn a corner (about 90°) and stop". Nobody can judge 90°, and the phone that is
/// being asked to turn already has the sensors to judge it: `AppState.headingMonitor` delivers a CLLocationManager
/// heading stream while Find is open, and the Walk page's own travel is already accumulated in metres
/// (`OwnVelocityEstimator.travelM`). So the turn is OBSERVED here instead of requested, and the copy is driven by
/// what was observed.
///
/// The rotation signal is also what the estimator needs: `RangeRateBearing`'s near-field fit is only identifiable
/// while the walker's own velocity vector changes direction (a straight walk is mirror-symmetric — see
/// `docs/spec/UWB-DIRECTION.md` §5.1). Angle delta from the heading at the start of the walk is therefore not a UI
/// prop: it is the manoeuvre the arrow is recovered from.
///
/// # The three states
///
/// | Phase | Condition |
/// |---|---|
/// | `walking` | travel < `walkFloorM` (1.68 m) — the range-rate window cannot hold a slope yet, so ask for the walk |
/// | `turning` | angular rate ≥ `turnRateFloorDegPerSec`, accumulating — a turn is happening; the total is kept |
/// | `settled` | no rotation and no travel for `stillAfterMs` — the turn ended and the phone is still, which is the state the estimator can resolve in |
///
/// They are derived in that order (see `derive(atMs:)`), and the order is part of the contract: a turn in progress
/// beats everything, and the travel floor beats `settled`, because below 1.68 m nothing can resolve and the only
/// truthful instruction is still "walk".
///
/// # Why 60° (defect 3, measured)
///
/// The user cannot tell a 45° turn from a 90° one, and the difference decides whether the screen works: measured,
/// 45° resolves 65% of the time 2 m past the corner and 34% if the walk continues to 4 m, while 90° holds 99-100%.
/// `underTurnDeg` (60°) is the line between "not enough" and "enough", and `GuidedTurnCopy` says so out loud
/// ("Keep turning a little more") rather than leaving the user to infer it from an arrow that does not appear.
///
/// Pure and deterministic: no clocks, no sensors, no I/O — every input is passed in, so `TurnGuidanceTests` drives
/// whole walks and turns with no device.
public struct TurnGuidance: Equatable, Sendable {
    /// What the Find screen should ask for right now. The `rawValue` is the `prompt_state_changed` log value.
    public enum Phase: String, Equatable, Sendable, CaseIterable {
        case walking
        case turning
        case settled
    }

    // MARK: Contract constants

    /// WALKING below this much travel, metres. 1.4 m/s (a walking pace) × 1.2 s: the shortest span in which the
    /// range-rate window (`RangeRateBearingTracker.maxRanges` = 25 samples at the ~10 Hz Nearby Interaction rate,
    /// `RangeRateBearing.minPairs` = 6, slope `window` = 3) can hold a usable slope. Under it nothing resolves and
    /// the only honest instruction is "walk".
    public static let walkFloorM = 1.68
    /// The turn is asked for once this much travel has been covered (the "about 1 m" of the copy), metres. The walk
    /// is under way; changing direction now is what the next `walkFloorM` of travel needs.
    public static let turnPromptTravelM = 1.0
    /// Angular rate at or above which the phone counts as turning, degrees per second: 90° over 6 s, i.e. a slow
    /// corner. A still phone's compass jitters by ~2° per sample (a few °/s), so 15°/s cannot fire on noise.
    public static let turnRateFloorDegPerSec = 15.0
    /// Per-sample heading change the accumulator ignores, degrees — the dead band that keeps compass noise out of
    /// `turnDeg`. Below `deadBandDeg` a sample is not rotation.
    public static let deadBandDeg = 2.0
    /// A turn has ENDED when no sample rotated beyond the dead band for this long, ms (≈ two 1 Hz headings).
    public static let turnEndIdleMs: Int64 = 1_500
    /// The phone counts as still when neither the heading nor the travel moved for this long, ms. One second — the
    /// same second the copy asks for ("Hold still for a second").
    public static let stillAfterMs: Int64 = 1_000
    /// Travel that counts as movement for the stillness test, metres (a phone held by a standing person sways well
    /// under 20 cm; one PDR step is 0.4–1.0 m).
    public static let stillTravelM = 0.2
    /// Under-turn advisory threshold, degrees: the measured cliff (see the type comment — 45° resolves 65% at 2 m
    /// past the corner and 34% at 4 m, 90° holds 99-100%). Under it the copy says "Keep turning a little more".
    public static let underTurnDeg = 60.0
    /// Goal of the walk progress hint, metres: the "about 2 m" the copy has always promised, and just past
    /// `walkFloorM`.
    public static let walkTargetM = 2.0

    // MARK: State (RAM only)

    /// The state the copy reads.
    public private(set) var phase: Phase = .walking
    /// Signed accumulated rotation since the walk started, degrees: positive = clockwise (to the walker's right).
    public private(set) var turnDeg: Double = 0
    /// True while the newest samples are rotating faster than `turnRateFloorDegPerSec` and the turn has not gone
    /// idle for `turnEndIdleMs`.
    public private(set) var isTurnInProgress = false
    /// The travel the progress hint reads, metres: the caller's PDR total for this Find session.
    public private(set) var travelM: Double = 0

    private var lastHeadingDeg: Double?
    private var lastSampleMs: Int64?
    private var lastRotationMs: Int64?
    private var travelAtLastMoveM: Double = 0
    private var lastMoveMs: Int64?
    private var startedMs: Int64?

    public init() {}

    /// Rotation magnitude accumulated so far, degrees — the quantity the under-turn advisory reads.
    public var turnMagnitudeDeg: Double { abs(turnDeg) }

    /// True once the walk has turned at least `underTurnDeg` in one direction: the manoeuvre the estimator needs.
    public var hasCompletedTurn: Bool { turnMagnitudeDeg >= Self.underTurnDeg }

    /// Forgets the walk (new Find session, new friend). Nothing is persisted.
    public mutating func reset() {
        self = TurnGuidance()
    }

    // MARK: Samples

    /// One own-heading sample, plus the travel so far.
    ///
    /// `headingDeg` is the compass heading in degrees (true or magnetic): the machine only ever uses DIFFERENCES, so
    /// the north reference cancels and a magnetic-only phone is as good as a true-north one. `travelM` is the PDR
    /// travel since Find opened (`OwnVelocityEstimator.travelM`).
    ///
    /// Out-of-order or duplicated instants are dropped (they would divide by a non-positive `dt`), exactly as
    /// `RangeRateBearingTracker.note` drops them for the same reason.
    @discardableResult
    public mutating func note(headingDeg: Double, atMs nowMs: Int64, travelM: Double) -> Phase {
        noteTravel(travelM, atMs: nowMs)
        guard headingDeg.isFinite, headingDeg >= 0 else { return derive(atMs: nowMs) }
        // A sample at or before the last one cannot be differenced and must not move the tracker backwards.
        if let lastMs = lastSampleMs, nowMs <= lastMs { return derive(atMs: nowMs) }
        if let last = lastHeadingDeg, let lastMs = lastSampleMs, nowMs > lastMs {
            let delta = Self.shortestSignedDelta(from: last, to: headingDeg)
            // The DEAD BAND: under it a sample is compass noise, not rotation, and it neither accumulates nor
            // counts as motion (so a still phone settles while its compass keeps twitching).
            if abs(delta) > Self.deadBandDeg {
                let rate = abs(delta) / (Double(nowMs - lastMs) / 1000)
                if rate >= Self.turnRateFloorDegPerSec {
                    turnDeg += delta
                    lastRotationMs = nowMs
                }
            }
        }
        lastHeadingDeg = headingDeg
        lastSampleMs = nowMs
        return derive(atMs: nowMs)
    }

    /// Re-derive the phase with no new heading sample, so a turn that ENDED between two headings leaves `.turning`
    /// on time and a walker who stopped shows `.settled`. The radar tick calls this once a second.
    @discardableResult
    public mutating func tick(atMs nowMs: Int64, travelM: Double) -> Phase {
        noteTravel(travelM, atMs: nowMs)
        return derive(atMs: nowMs)
    }

    /// Roughly still: no rotation beyond the dead band for `stillAfterMs` AND no travel beyond `stillTravelM` for
    /// `stillAfterMs`. A machine that has not seen a sample yet is not still (it has not observed anything).
    public func isStill(atMs nowMs: Int64) -> Bool {
        guard let rotationSince = lastRotationMs ?? startedMs,
              let moveSince = lastMoveMs ?? startedMs else { return false }
        return nowMs - rotationSince >= Self.stillAfterMs && nowMs - moveSince >= Self.stillAfterMs
    }

    /// Shortest signed rotation from `from` to `to`, degrees in (-180, 180]; positive = clockwise (0 → 90 = right).
    /// A turn through 350° → 10° is +20°, not −340°.
    public static func shortestSignedDelta(from: Double, to: Double) -> Double {
        var d = (to - from).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d <= -180 { d += 360 }
        return d
    }

    // MARK: Derivation

    /// The three states, in the documented order.
    ///
    /// 1. `turning` — a turn is in progress: the user is mid-manoeuvre whatever the travel says.
    /// 2. `walking` — travel < `walkFloorM`: nothing can resolve yet, and a walker who stopped at 1 m must still be
    ///    asked to walk (this precedence is deliberate and pinned by a test).
    /// 3. `settled` — the phone is roughly still: the turn ended and the walk stopped, the state a bearing can be
    ///    recovered in.
    /// 4. `walking` — otherwise: still walking, no turn yet (or a turn finished and the walk continued).
    private mutating func derive(atMs nowMs: Int64) -> Phase {
        isTurnInProgress = lastRotationMs.map { nowMs - $0 <= Self.turnEndIdleMs } ?? false
        if isTurnInProgress {
            phase = .turning
        } else if travelM < Self.walkFloorM {
            phase = .walking
        } else if isStill(atMs: nowMs) {
            phase = .settled
        } else {
            phase = .walking
        }
        return phase
    }

    /// Travel bookkeeping for the stillness test.
    ///
    /// A travel that goes BACKWARDS means a new Find session (the source resets its PDR total), so the baseline
    /// restarts instead of reading as negative movement.
    private mutating func noteTravel(_ travel: Double, atMs nowMs: Int64) {
        guard travel.isFinite, travel >= 0 else { return }
        if startedMs == nil {
            startedMs = nowMs
            lastMoveMs = nowMs
            travelAtLastMoveM = travel
        }
        if travel + 0.05 < travelM {
            travelM = travel
            travelAtLastMoveM = travel
            lastMoveMs = nowMs
            return
        }
        travelM = max(travelM, travel)
        if travelM - travelAtLastMoveM > Self.stillTravelM {
            travelAtLastMoveM = travelM
            lastMoveMs = nowMs
        }
    }
}

/// The Find screen's guidance copy, driven by `TurnGuidance.Phase`.
///
/// The words ARE the feature: the previous sentence asked the user to judge "about 90°", which is unobservable, so
/// every line below either states something the app just measured or asks for a motion the app can check. The exact
/// strings are asserted by `TurnGuidanceTests.testGuidedCopyIsExact`, because a reworded line is a behaviour change
/// here, not a cosmetic one.
public enum GuidedTurnCopy {
    /// WALKING, under `TurnGuidance.turnPromptTravelM`. The progress hint below makes the wait legible.
    public static let walk = "Walk a few steps while holding the phone up"
    /// WALKING past `turnPromptTravelM`, or a turn that has already gone past `TurnGuidance.underTurnDeg`.
    public static let turn = "Turn left or right until the arrow appears"
    /// TURNING, under `TurnGuidance.underTurnDeg` — the measured "45° is not enough" case (defect 3).
    public static let keepTurning = "Keep turning a little more"
    /// SETTLED with no bearing: the range-rate window needs the phone to stop moving.
    public static let holdStill = "Hold still for a second"

    /// The progress hint under the walk line: how much of `TurnGuidance.walkTargetM` is behind the walker.
    public static func progress(travelM: Double) -> String {
        let done = min(max(travelM.isFinite ? travelM : 0, 0), TurnGuidance.walkTargetM)
        return String(format: "%.1f m of %.0f m", done, TurnGuidance.walkTargetM)
    }

    /// The whole walk line: the instruction plus its progress hint ("1.2 m of 2 m").
    public static func walkingText(travelM: Double) -> String {
        "\(walk) · \(progress(travelM: travelM))"
    }

    /// The line the Find screen shows, or `nil` when there is nothing to ask — a bearing is on screen, which is the
    /// only state in which the prompt must disappear.
    public static func text(
        phase: TurnGuidance.Phase,
        travelM: Double,
        turnDeg: Double,
        hasArrow: Bool
    ) -> String? {
        guard !hasArrow else { return nil }
        switch phase {
        case .turning:
            // Under the measured cliff the manoeuvre is not enough yet; past it, the only thing left is to keep
            // going until the arrow appears.
            return abs(turnDeg) < TurnGuidance.underTurnDeg ? keepTurning : turn
        case .settled:
            return holdStill
        case .walking:
            return travelM < TurnGuidance.turnPromptTravelM ? walkingText(travelM: travelM) : turn
        }
    }
}
