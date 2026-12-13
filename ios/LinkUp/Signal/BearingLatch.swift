import Foundation

/// UWB-GUIDED-TURN — the bearing latch (defect 1): the arrow is HELD, not re-derived.
///
/// # The defect this fixes
///
/// `RangeRateBearingTracker.bearing()` answers with a bearing only while its last solve is usable AND younger than
/// `freshness` (2 s). That is the right gate for a NUMBER and the wrong gate for an ARROW: the arrow's inputs (a
/// differenced range slope, the walker's own velocity) wobble, so a recovered bearing can appear in one window and
/// be retracted in the next. To the user that is not a missing measurement, it is a broken screen — a bearing that
/// disappears is worse than no bearing at all.
///
/// So a bearing, once obtained for the current peer, is HELD: through later refusals, through window changes,
/// through `freshness`, and through the copy's own "hold still" second. It is dropped only when one of exactly six
/// things is true, and each of them means the held bearing genuinely no longer describes where the peer is:
///
/// | Rule | `Invalidation` | When |
/// |---|---|---|
/// | 1 | `peer_changed` | the peer is not the peer the bearing was obtained for. A bearing belongs to one friend and is never carried across |
/// | 2 | `distance_jumped` | the peer's range moved more than `maxUnexplainedRangeM` beyond what the walker's own travel accounts for. The solve declares the peer *stationary*; range change that MY walking cannot explain means the peer walked, so the declaration the hold rests on is gone |
/// | 3 | `ttl_expired` | no peer range has ARRIVED for longer than `ttlMs`. Not "the arrow is old" — the measurement stopped, so the held bearing describes a peer nobody is looking at |
/// | 4 | `travelled` | the walker moved more than `maxTravelM` since the bearing was obtained. A bearing is a direction from a POINT, and at the shortest standoff this estimator is used at (~2 m) 3 m of travel swings the true bearing by `atan(3 / 2)` = 56° |
/// | 5 | `bearing_changed` | a NEWER solve disagrees with the held bearing by more than both sigmas plus `angularMarginDeg`. This is the rule that measures the quantity a moving peer actually changes: a side-step at constant range moves the bearing and barely moves the range |
/// | 6 | `walker_stopped` | the walker has not moved for `stoppedTimeoutMs`. Rules 2 and 5 are the ONLY detectors of peer motion, and BOTH need something the walker's own stride produces: rule 2 needs a range change net of my travel, and rule 5 needs a *newer solve*, which the solver refuses to produce while I am standing still (`RangeRateBearing.motionGate`: `peer_stationary` / `motion_too_small` under `minPeerSpeedMps`). A stationary walker therefore cannot see ANY peer motion whose radial component stays inside `maxUnexplainedRangeM` — a peer circling at constant radius keeps the metres exact and the arrow arbitrarily wrong, forever. The hold is bounded by the walker's own stillness because stillness is what removed the evidence |
///
/// Each rule is pinned by its own test in `BearingLatchTests`, and the rule ORDER is pinned too: a call reports at
/// most one reason (the first rule that fires), because that is the reason the log should name.
///
/// RAM only, no clock, no I/O: the caller passes `nowMs`, so every rule is a pure function of its inputs.
public struct BearingLatch: Equatable, Sendable {
    /// Why a held bearing was dropped. The `rawValue` is the `arrow_invalidated` log value.
    public enum Invalidation: String, Equatable, Sendable, CaseIterable {
        /// RULE 1 — the peer is no longer the same peer.
        case peerChanged = "peer_changed"
        /// RULE 2 — the peer's range moved beyond what my own travel explains.
        case distanceJumped = "distance_jumped"
        /// RULE 3 — the peer's ranges stopped arriving for longer than `ttlMs`.
        case ttlExpired = "ttl_expired"
        /// RULE 4 — the walker moved past `maxTravelM` since the bearing was obtained.
        case travelled = "travelled"
        /// RULE 5 — a newer solve says the peer is somewhere else.
        case bearingChanged = "bearing_changed"
        /// RULE 6 — the walker stopped moving, so nothing can re-verify the hold any more.
        case walkerStopped = "walker_stopped"
        }

    /// A bearing the solver produced for one instant: the only thing that can fill the latch.
    public struct Candidate: Equatable, Sendable {
        public var bearingDeg: Double
        public var sigmaDeg: Double

        public init(bearingDeg: Double, sigmaDeg: Double) {
            self.bearingDeg = bearingDeg
            self.sigmaDeg = sigmaDeg
        }
    }

    /// What is being held, with the baseline every invalidation rule is measured from.
    public struct Held: Equatable, Sendable {
        public var bearingDeg: Double
        public var sigmaDeg: Double
        public var peerKey: String
        /// The peer's range when the bearing was obtained (`nil` if none had been seen), in metres.
        public var rangeM: Double?
        /// The walker's travel when the bearing was obtained, metres.
        public var travelM: Double
        /// When the bearing was obtained, same clock as `update(nowMs:)`.
        public var atMs: Int64

        public init(bearingDeg: Double, sigmaDeg: Double, peerKey: String, rangeM: Double?, travelM: Double,
                    atMs: Int64) {
            self.bearingDeg = bearingDeg
            self.sigmaDeg = sigmaDeg
            self.peerKey = peerKey
            self.rangeM = rangeM
            self.travelM = travelM
            self.atMs = atMs
        }
    }

    // MARK: Contract constants

    /// RULE 3: no peer range arrived for this long, ms. 3 s is ~30 missed Nearby Interaction updates at the ~10 Hz
    /// rate — the session is not ranging — and a peer can walk 4 m in that time.
    public static let ttlMs: Int64 = 3_000
    /// RULE 5: how far a newer solve may disagree with the held bearing before the hold is dropped, degrees, on
    /// top of the two sigmas. This is a deadband, not a tolerance: two solves of the same window routinely differ
    /// by a couple of degrees, and re-latching on that would bring back the flicker the latch exists to stop.
    public static let angularMarginDeg = 5.0
    /// RULE 2's sensitivity: the range change, net of the walker's own travel, that a 5-10 cm UWB range signal
    /// cannot explain, metres. This is the EVIDENCE that the peer moved, and it is what makes a peer who
    /// side-steps at constant range detectable at all: at a 3 m standoff, 0.5 m/s of tangential motion shifts the
    /// range by 0.1 m in 1.6 s and by 0.35 m in 2.3 s, where the old bare 1.5 m threshold needed 6.8 s and let the
    /// arrow sit 48 deg wrong. 0.35 m is 3.5-7 sigma of the noise, so it is motion, not jitter.
    public static let maxUnexplainedRangeM = 0.35
    /// RULE 4: own-travel budget since the bearing was obtained, metres. `atan(3 / 2)` = 56°, well past the ±25°
    /// wedge `FindCompass` refuses beyond, so past this the arrow points where the peer no longer is.
    ///
    /// UWB-DIRECTION-ACCURACY (task 194edba9): this used to be the WHOLE rule, and it is the wrong shape. A held
    /// bearing is a bearing FROM A POINT, so the error a hold accumulates is `atan(travel / standoff)` — it depends
    /// on how far away the peer is, which a constant cannot know. A constant 3 m is 6.4° of error at 26 m and
    /// **56° at the 2 m standoff this latch is actually used at**, and a 56° arrow drawn inside a ±2° wedge is the
    /// "distance right, direction off" report this task exists to explain. So the budget is now the travel that
    /// keeps the hold inside `maxHoldErrorDeg`, capped at this value for distant peers.
    public static let maxTravelM = 3.0
    /// The largest bearing error a HOLD is allowed to accumulate, degrees. Deliberately the same number as
    /// `FindCompass.maxWedgeDeg`: the screen refuses to draw an arrow whose wedge exceeds 25°, so a hold that
    /// silently drifts past 25° while carrying a 2° wedge is a defect in one component and a lie in the other.
    public static let maxHoldErrorDeg = 25.0
    /// RULE 6: how long a held bearing survives with NO walker motion, ms.
    ///
    /// FIND-ARROW-HOLD (task b38e79f6): the hold used to be unbounded in the one state where the evidence for it has
    /// stopped arriving. Every other rule is fed by something the walker's own stride produces (rule 2 nets the range
    /// against my travel, rules 4 and 5 exist only while I move), so a walker who stands still keeps an arrow that
    /// cannot be re-verified by ANY input: `RangeRateBearing.motionGate` refuses at `rms|v_self| < minPeerSpeedMps`
    /// (`peer_stationary`), and a peer circling at constant radius changes no range at all.
    ///
    /// 5 s is the same hold the screen already promises (`FindCompass.arrowExitSec`, `UWBSpikeFinding.directionHoldSec`),
    /// and it is longer than rule 3's `ttlMs` on purpose: "the measurement stopped" is the more specific reason and
    /// must win when ranges actually stop.
    public static let stoppedTimeoutMs: Int64 = 5_000
    /// Walker travel that counts as "moved", metres for rule 6. The same still threshold `TurnGuidance.stillTravelM`
    /// uses (a phone held by a standing person sways well under 20 cm; one PDR step is 0.4-1.0 m), restated here
    /// because this type is Foundation-only and deliberately depends on nothing else in the module.
    public static let motionEpsilonM = 0.2

    // MARK: State

    /// The bearing the Find screen may draw, or `nil`. Never replaced while held (see `update`).
    public private(set) var held: Held?
    /// The clock of the newest peer range that reached `update`. RULE 3 measures THIS, not the age of the bearing:
    /// what has to keep arriving is the measurement.
    public private(set) var lastSampleMs: Int64?
    /// The newest peer range, metres.
    public private(set) var lastRangeM: Double?
    /// The newest walker travel, metres. Read by `sigmaDeg(for:)`, because the uncertainty of a HELD bearing
    /// grows with travel and the displayed wedge has to say so.
    public private(set) var lastTravelM: Double?
    /// RULE 6: when the walker last moved by `motionEpsilonM`, same clock as `update(nowMs:)`. Seeded from the travel
    /// TOTAL on the first call ever (never from a zero baseline, which would read an already-walked walker as having
    /// just started) and re-seeded when the total goes backwards (a new Find session reset PDR).
    public private(set) var lastMotionMs: Int64?
    /// The travel total the motion bookkeeping is measured from, metres.
    private var motionBaselineM: Double?

    public init() {}

    /// Forgets everything (Find closed, session stopped, a native direction took over).
    public mutating func reset() {
        held = nil
        lastSampleMs = nil
        lastRangeM = nil
        lastTravelM = nil
        lastMotionMs = nil
        motionBaselineM = nil
    }

    /// One update of the latch: the facts of this instant in, the surviving arrow out.
    ///
    /// Call it once per peer-range observation (the Nearby Interaction update rate) and once per timer tick.
    ///
    /// - Parameters:
    ///   - nowMs: monotonic milliseconds (the caller's clock; the app uses `ProcessInfo.systemUptime`).
    ///   - peerKey: the peer the observation belongs to. `nil` on a timer tick, which then SKIPS rule 1 — a tick
    ///     carries no identity claim and must not look like a peer change.
    ///   - rangeM: the peer's range in this observation, or `nil` when this call is a timer tick.
    ///   - travelM: the walker's own travel since Find opened, metres.
    ///   - solve: a usable bearing for this instant, or `nil` when the solver refused / nothing new arrived.
    /// - Returns: the invalidation that fired, if this call dropped a held bearing.
    @discardableResult
    public mutating func update(
        nowMs: Int64,
        peerKey: String?,
        rangeM: Double?,
        travelM: Double,
        solve: Candidate?
    ) -> Invalidation? {
        // RULE 1 — a bearing belongs to one peer, and is never carried across a peer change.
        if let holding = held, let peerKey, holding.peerKey != peerKey {
            reset()
            return .peerChanged
        }
        // Sample bookkeeping is booked AFTER rule 1, so a different peer's range can never refresh this peer's TTL.
        if let rangeM, rangeM.isFinite, rangeM >= 0 {
            lastSampleMs = nowMs
            lastRangeM = rangeM
        }
        if travelM.isFinite { lastTravelM = travelM }
        noteWalk(travelM: travelM, nowMs: nowMs)
        if let holding = held {
            // RULE 3 — the measurement stopped arriving. A bearing obtained before any range was ever seen is timed
            // from the moment it was obtained, so no held arrow can be immortal. Note that this rule and rule 2 are
            // mutually exclusive by construction: a range arriving here refreshes the clock above, so the only call
            // that can reach `ttl_expired` carried no range and has nothing to compare a jump against.
            let sampleClock = lastSampleMs ?? holding.atMs
            if nowMs - sampleClock > Self.ttlMs {
                held = nil
                return .ttlExpired
            }
            // RULE 2 — the peer's range moved further than ranging noise can explain, NET of my own travel.
            // Walking straight at a stationary peer changes the range at walking speed and does not change the
            // bearing at all, so an unexplained-change test is the only form of this rule that is not also a
            // false-invalidation generator.
            if let now = lastRangeM, let then = holding.rangeM {
                let walkerDroveM = abs(travelM - holding.travelM)
                let unexplainedM = abs(now - then) - (walkerDroveM.isFinite ? walkerDroveM : 0)
                if unexplainedM > Self.maxUnexplainedRangeM {
                    held = nil
                    return .distanceJumped
                }
            }
            // RULE 5 — a newer solve says the peer is somewhere else. THIS is the quantity that matters for a
            // moving peer: a side-step at constant range changes the bearing and barely changes the range, so the
            // angular disagreement is the only signal there is. The budget is both sigmas plus a deadband, so a
            // noisy re-solve of the same window cannot invalidate, but a genuine 30 deg move can.
            if let solve, solve.bearingDeg.isFinite, solve.sigmaDeg.isFinite, solve.sigmaDeg >= 0 {
                let delta = abs(Self.wrap180(solve.bearingDeg - holding.bearingDeg))
                let budget = holding.sigmaDeg + solve.sigmaDeg + Self.angularMarginDeg
                if delta > budget {
                    held = nil
                    return .bearingChanged
                }
            }
            // RULE 4 — the walker has moved far enough that the bearing from the old point is no longer the
            // bearing. The budget is the STANDOFF's, not a constant: the error a hold accumulates by MY motion is
            // atan(travel / standoff), and that is the same quantity `sigmaDeg(for:)` adds to the wedge.
            if travelM.isFinite, abs(travelM - holding.travelM) > Self.travelBudgetM(standoffM: holding.rangeM) {
                held = nil
                return .travelled
            }
            // RULE 6 — the walker stopped, so the hold has lost its only means of re-verification. Rules 2 and 5 are
            // the ONLY detectors of peer motion, and both need my own stride: rule 2 nets the range change against my
            // travel, and rule 5 needs a NEWER solve, which `RangeRateBearing.motionGate` refuses to produce while I
            // stand still (`peer_stationary` under `minPeerSpeedMps`). A peer walking an arc around a stationary
            // walker changes no range, so without this rule the arrow is immortal AND unfalsifiable: the metres stay
            // exact while the bearing rotates away, which is the "distance right, direction plainly wrong" report.
            //
            // Measured from the later of (the bearing was obtained) and (I last moved): a solve cannot be obtained
            // while still (the motion gate refuses at `rms|v_self| < minPeerSpeedMps`), so the obtain time is a
            // motion time, and a hold always gets its full `stoppedTimeoutMs`.
            let motionClock = max(lastMotionMs ?? holding.atMs, holding.atMs)
            if nowMs - motionClock > Self.stoppedTimeoutMs {
                held = nil
                return .walkerStopped
            }
            // Still holding. A newer candidate does NOT replace it: that is what makes the arrow stable, and it is
            // pinned by `testHoldsThroughLaterWindowsAndIsNeverReplaced`.
            return nil
        }
        // Nothing held: the first usable bearing for this peer is latched with its baselines.
        if let solve, let peerKey,
           solve.bearingDeg.isFinite, solve.sigmaDeg.isFinite, solve.sigmaDeg >= 0 {
            held = Held(
                bearingDeg: solve.bearingDeg,
                sigmaDeg: solve.sigmaDeg,
                peerKey: peerKey,
                rangeM: lastRangeM,
                travelM: travelM.isFinite ? travelM : 0,
                atMs: nowMs
            )
            // Rule 6's clock starts at the bearing, not at whatever the motion bookkeeping last saw: a solve is
            // itself proof of movement, and a hold must never be born already expired.
            lastMotionMs = nowMs
            if travelM.isFinite { motionBaselineM = travelM }
        }
        return nil
    }

    /// RULE 6's motion bookkeeping: remember when the walker last moved `motionEpsilonM`. A travel total that goes
    /// BACKWARDS is a new Find session (the PDR source resets to 0), which re-seeds the baseline instead of reading as
    /// a large backwards move — the same rule `TurnGuidance.noteTravel` applies for the same reason.
    private mutating func noteWalk(travelM: Double, nowMs: Int64) {
        guard travelM.isFinite else { return }
        guard let baseline = motionBaselineM else {
            motionBaselineM = travelM
            if lastMotionMs == nil { lastMotionMs = nowMs }
            return
        }
        if travelM + Self.motionEpsilonM < baseline {
            motionBaselineM = travelM
            lastMotionMs = nowMs
            return
        }
        if abs(travelM - baseline) >= Self.motionEpsilonM {
            motionBaselineM = travelM
            lastMotionMs = nowMs
        }
    }

    /// How far the walker may travel while holding a bearing at `standoffM`, metres.
    ///
    /// `tan(maxHoldErrorDeg) x standoff`, capped at `maxTravelM`. An unknown standoff keeps the historical cap:
    /// with no range there is nothing to be clever about, and rule 3 bounds that case on time anyway.
    public static func travelBudgetM(standoffM: Double?) -> Double {
        guard let standoffM, standoffM.isFinite, standoffM > 0 else { return maxTravelM }
        let budget = tan(maxHoldErrorDeg * Double.pi / 180) * standoffM
        return min(maxTravelM, budget)
    }

    /// The bearing error a hold has accumulated by travelling, degrees: `atan(travel / standoff)`.
    public static func travelGrowthDeg(standoffM: Double?, travelM: Double) -> Double {
        guard let standoffM, standoffM.isFinite, standoffM > 0,
              travelM.isFinite, travelM > 0 else { return 0 }
        return atan(travelM / standoffM) * 180 / Double.pi
    }

    /// Shortest signed difference `b - a`, degrees in (-180, 180]. Local and private: this type is Foundation-only
    /// and deliberately depends on nothing else in the module, so a port of it is a transcription.
    static func wrap180(_ deg: Double) -> Double {
        var v = deg.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 }
        if v <= -180 { v += 360 }
        return v
    }

    /// How long the current hold has been held, seconds, or `nil` when nothing is held.
    ///
    /// FIND-DIRECTION-UI-TRUTH (task b38e79f6): this is the age the Find screen needs, and it is deliberately NOT
    /// `lastSampleMs`'s age. The latch holds through solver refusals — a walker who stops keeps receiving peer ranges
    /// (so rule 3 never fires) with an unchanged range (rule 2), no travel (rule 4) and no newer solve to disagree
    /// with (rule 5), which means a held bearing can be minutes old while every latch rule is satisfied. The screen
    /// must be able to say how old the ANGLE is; `FindArrowTruth.solvedHoldMaxAgeSec` is the bound it applies.
    public func heldAgeSec(nowMs: Int64) -> Double? {
        guard let held, nowMs >= held.atMs else { return nil }
        return Double(nowMs - held.atMs) / 1000
    }

    /// The `±sigma` of the held bearing for `peerKey`, or `nil`. The Find screen draws its wedge from this.
    ///
    /// UWB-DIRECTION-ACCURACY (task 194edba9): this used to return `held.sigmaDeg` — the solver's sigma at the
    /// INSTANT the bearing was obtained — for as long as the hold survived, however far the walker walked. That
    /// made the wedge a lie in the optimistic direction: a measured 54.5° of true error behind a ±2.0° cone. The
    /// solver's sigma is still the floor (the measurement was that good when it was taken); the travel the hold
    /// has since accumulated is added to it in quadrature-free degrees, because the two are not independent
    /// noises but one measured number plus one geometric drift.
    public func sigmaDeg(for peerKey: String) -> Double? {
        guard let held, held.peerKey == peerKey, held.sigmaDeg.isFinite else { return nil }
        let travelled = (lastTravelM ?? held.travelM) - held.travelM
        // The same quantity rule 4 invalidates on, in the same units: the wedge crosses
        // `FindCompass.maxWedgeDeg` exactly when the travel rule is about to fire, so the arrow stops being drawn
        // rather than being drawn too narrow. The two are consistent by construction, not by coincidence.
        return held.sigmaDeg + Self.travelGrowthDeg(standoffM: held.rangeM, travelM: travelled)
    }
}
