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
/// through `freshness`, and through the copy's own "hold still" second. It is dropped only when one of exactly four
/// things is true, and each of them means the held bearing genuinely no longer describes where the peer is:
///
/// | Rule | `Invalidation` | When |
/// |---|---|---|
/// | 1 | `peer_changed` | the peer is not the peer the bearing was obtained for. A bearing belongs to one friend and is never carried across |
/// | 2 | `distance_jumped` | the peer's range moved more than `maxDistanceJumpM` since the bearing was obtained. The solve declares the peer *stationary*; a 1.5 m change in a 5–10 cm ranging signal means the peer walked, so the declaration it rests on is gone |
/// | 3 | `ttl_expired` | no peer range has ARRIVED for longer than `ttlMs`. Not "the arrow is old" — the measurement stopped, so the held bearing describes a peer nobody is looking at |
/// | 4 | `travelled` | the walker moved more than `maxTravelM` since the bearing was obtained. A bearing is a direction from a POINT, and at the shortest standoff this estimator is used at (~2 m) 3 m of travel swings the true bearing by `atan(3 / 2)` = 56° |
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
        /// RULE 2 — the peer's range jumped past `maxDistanceJumpM`.
        case distanceJumped = "distance_jumped"
        /// RULE 3 — the peer's ranges stopped arriving for longer than `ttlMs`.
        case ttlExpired = "ttl_expired"
        /// RULE 4 — the walker moved past `maxTravelM` since the bearing was obtained.
        case travelled = "travelled"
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
    /// RULE 2: a peer-range change this large since the bearing was obtained, metres. Nearby Interaction reports
    /// centimetres (5–10 cm jitter), so 1.5 m is more than 15 sigma of noise: it is motion.
    public static let maxDistanceJumpM = 1.5
    /// RULE 4: own-travel budget since the bearing was obtained, metres. `atan(3 / 2)` = 56°, well past the ±25°
    /// wedge `FindCompass` refuses beyond, so past this the arrow points where the peer no longer is.
    public static let maxTravelM = 3.0

    // MARK: State

    /// The bearing the Find screen may draw, or `nil`. Never replaced while held (see `update`).
    public private(set) var held: Held?
    /// The clock of the newest peer range that reached `update`. RULE 3 measures THIS, not the age of the bearing:
    /// what has to keep arriving is the measurement.
    public private(set) var lastSampleMs: Int64?
    /// The newest peer range, metres.
    public private(set) var lastRangeM: Double?

    public init() {}

    /// Forgets everything (Find closed, session stopped, a native direction took over).
    public mutating func reset() {
        held = nil
        lastSampleMs = nil
        lastRangeM = nil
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
            // RULE 2 — the peer's range moved further than ranging noise can explain.
            if let now = lastRangeM, let then = holding.rangeM, abs(now - then) > Self.maxDistanceJumpM {
                held = nil
                return .distanceJumped
            }
            // RULE 4 — the walker has moved far enough that the bearing from the old point is no longer the bearing.
            if travelM.isFinite, abs(travelM - holding.travelM) > Self.maxTravelM {
                held = nil
                return .travelled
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
        }
        return nil
    }

    /// The `±sigma` of the held bearing for `peerKey`, or `nil`. The Find screen draws its wedge from this: a
    /// latched bearing carries the solver's own sigma, so the arrow is drawn as wide as the measurement was.
    public func sigmaDeg(for peerKey: String) -> Double? {
        guard let held, held.peerKey == peerKey, held.sigmaDeg.isFinite else { return nil }
        return held.sigmaDeg
    }
}
