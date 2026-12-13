import Foundation

/// TE-1 local relay policy (`docs/research/transport-efficiency.md` §4, defaults from TE-0
/// `docs/research/relay-sim-results.md`, preset `te1_l2_nothrottle`).
///
/// Every rule is local: no byte on the air changes, and phones with and without TE-1 interoperate
/// (`SPEC.md` §6.2: relayed frames MAY be limited by local policy). `RelayPolicy.baseline` keeps the
/// v1.2 behaviour exactly. Mirrors `core/relay/policies.mjs`, so the simulator results apply.
public struct RelayPolicy: Equatable, Sendable {
    /// Copy budget L for a relay copy: linear from `lowL` at `lowDensity` LinkUp neighbours to `highL` at `highDensity`.
    public struct CopyBudget: Equatable, Sendable {
        public var lowDensity: Int
        public var lowL: Int
        public var highDensity: Int
        public var highL: Int

        public init(lowDensity: Int = 10, lowL: Int = 4, highDensity: Int = 50, highL: Int = 2) {
            self.lowDensity = lowDensity
            self.lowL = lowL
            self.highDensity = highDensity
            self.highL = highL
        }
    }

    /// Identity-read throttle: at `density` or more neighbours, at most one unknown-peer connect per `minIntervalSec`.
    public struct IdentityThrottle: Equatable, Sendable {
        public var density: Int
        public var minIntervalSec: Double

        public init(density: Int = 30, minIntervalSec: Double = 2.5) {
            self.density = density
            self.minIntervalSec = minIntervalSec
        }
    }

    public var name: String
    /// §4.1: after this many duplicate receptions of a relay copy, offer it to its `dst` only (nil = off).
    public var dupSuppressC: Int?
    public var bcastDupSuppressC: Int
    /// §4.2: copy budget for relay copies (nil = off). Relayed BCAST: unlimited below `highDensity`, then log2 fanout.
    public var copyBudget: CopyBudget?
    /// §4.3: purge queued STAGE_UPDATE frames superseded by a newer one for the same stage.
    public var supersede: Bool
    /// §4.4: at most this many queued relay copies per `src_id` (nil = off).
    public var perSourceCap: Int?
    /// §4.4: evict other relayed < waiting-for-dst < own; never evict an own frame for a relayed one.
    public var classEviction: Bool
    /// §4.5: connection ranking (dst first, RSSI floor, exploration slot).
    public var rankConnections: Bool
    public var rssiFloorDbm: Int
    public var explorationSlots: Int
    /// §4.6: identity-read throttle (nil = off). TE-0 decision: a separate flag, default OFF.
    public var identityThrottle: IdentityThrottle?

    public init(
        name: String,
        dupSuppressC: Int? = nil,
        bcastDupSuppressC: Int = 4,
        copyBudget: CopyBudget? = nil,
        supersede: Bool = false,
        perSourceCap: Int? = nil,
        classEviction: Bool = false,
        rankConnections: Bool = false,
        rssiFloorDbm: Int = -88,
        explorationSlots: Int = 1,
        identityThrottle: IdentityThrottle? = nil
    ) {
        self.name = name
        self.dupSuppressC = dupSuppressC
        self.bcastDupSuppressC = bcastDupSuppressC
        self.copyBudget = copyBudget
        self.supersede = supersede
        self.perSourceCap = perSourceCap
        self.classEviction = classEviction
        self.rankConnections = rankConnections
        self.rssiFloorDbm = rssiFloorDbm
        self.explorationSlots = explorationSlots
        self.identityThrottle = identityThrottle
    }

    /// Shipping v1.2 behaviour: every rule off.
    public static let baseline = RelayPolicy(name: "baseline")

    /// TE-0 recommended defaults (`te1_l2_nothrottle`, decided in bus #3331).
    public static let te1 = RelayPolicy(
        name: "te1_l2_nothrottle",
        dupSuppressC: 2,
        bcastDupSuppressC: 4,
        copyBudget: CopyBudget(),
        supersede: true,
        perSourceCap: 16,
        classEviction: true,
        rankConnections: true,
        rssiFloorDbm: -88,
        explorationSlots: 1,
        identityThrottle: nil
    )

    public var isBaseline: Bool { self == .baseline }

    // MARK: - Feature flags (UserDefaults; a launch argument `-linkup.te1RelayPolicy.v1 YES` also sets them)

    public static let enabledDefaultsKey = "linkup.te1RelayPolicy.v1"
    public static let identityThrottleDefaultsKey = "linkup.te1IdentityThrottle.v1"

    /// TE-1 is OFF unless the flag is set (default ON only after the physical test). The identity throttle is a
    /// separate flag on top of TE-1, also OFF by default.
    public static func fromDefaults(_ defaults: UserDefaults) -> RelayPolicy {
        guard defaults.bool(forKey: enabledDefaultsKey) else { return .baseline }
        var policy = RelayPolicy.te1
        if defaults.bool(forKey: identityThrottleDefaultsKey) {
            policy.identityThrottle = IdentityThrottle()
            policy.name = "te1_l2"
        }
        return policy
    }

    // MARK: - Rules (pure, unit-tested)

    /// L(density), as `copyBudgetFor` in `core/relay/policies.mjs`.
    public static func copyBudget(density: Int, _ budget: CopyBudget) -> Int {
        if density <= budget.lowDensity { return budget.lowL }
        if density >= budget.highDensity { return budget.highL }
        let f = Double(density - budget.lowDensity) / Double(budget.highDensity - budget.lowDensity)
        let l = (Double(budget.lowL) + f * Double(budget.highL - budget.lowL)).rounded()
        return max(budget.highL, Int(l))
    }

    /// Relayed BCAST fanout at high density: max(2, ⌈log2(density + 1)⌉).
    public static func bcastFanout(density: Int) -> Int {
        max(2, Int(ceil(log2(Double(max(1, density)) + 1))))
    }

    /// Whether a queued frame may be offered to `peerId` under this policy. Own frames and delivery to the frame's
    /// `dst` are never limited.
    public func mayOffer(
        frame: LinkUpFrame,
        isOwn: Bool,
        to peerId: Data,
        dupCount: Int,
        nonDstSends: Int,
        density: Int
    ) -> Bool {
        if isOwn || frame.dstId == peerId { return true }
        if let c = dupSuppressC {
            let threshold = frame.type == .bcast ? bcastDupSuppressC : c
            if dupCount >= threshold { return false }
        }
        if let budget = copyBudget {
            let limit: Int
            if frame.type == .bcast {
                guard density >= budget.highDensity else { return true }
                limit = Self.bcastFanout(density: density)
            } else {
                limit = Self.copyBudget(density: density, budget)
            }
            if nonDstSends >= limit { return false }
        }
        return true
    }

    /// Eviction class (lower is evicted first): 0 other relayed, 1 waiting for its dst, 2 own.
    public static func evictionClass(frame: LinkUpFrame, isOwn: Bool) -> Int {
        if isOwn { return 2 }
        if frame.type != .bcast && frame.hopCount >= frame.maxHops { return 1 }
        return 0
    }

    /// Supersede key: frames with the same key replace each other, newest `created_at` wins.
    /// - STAGE_UPDATE: per signer and stage.
    /// - HEATMAP: per signer (one global snapshot).
    /// ALERT and LOW-6 REPORT/VOTE/RESOLVE are never superseded (ania-gemini, #3316).
    public static func supersedeKey(for frame: LinkUpFrame) -> String? {
        guard frame.type == .bcast, let payload = frame.broadcastPayload else { return nil }
        if payload.kind == .heatmap {
            return "heatmap|\(frame.srcId.hexString)"
        }
        guard payload.kind == .stageUpdate, let update = try? payload.decodeStageUpdate() else {
            return nil
        }
        return "stage|\(frame.srcId.hexString)|\(update.stage)"
    }
}

/// Cumulative connection counters for the LOG-v1 `relay_stats` event (TE-0 addendum). Owned by `LinkUpBLEManager`.
public struct RelayTransportCounters: Equatable, Sendable {
    public var connects: Int = 0
    public var identityConnects: Int = 0
    public var connectFailures: Int = 0
    public var txFrames: Int = 0
    public var density: Int = 0

    public init() {}
}
