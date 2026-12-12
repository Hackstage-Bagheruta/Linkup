import Foundation

// MARK: - RADAR-3 radar-only friend GPS (docs/spec/RADAR-3.md, core/radar/radar.mjs)

/// Pure RADAR-3 policy: when to send a `LOC` (0x04) to a paired friend, how long a received fix is kept, and
/// which source draws the friend on the radar. Port of `core/radar/radar.mjs`; replays
/// `core/radar/traces/radar3_vectors.json` in `Radar3VectorTests`. Positions are never shown on the map.
public enum Radar3 {
    public static let ttlSec: UInt16 = 30
    /// Radar open on my side, or the friend sent `FLAG_REQ`: one `LOC` per friend per 5 s.
    public static let minTxIntervalSec: UInt32 = 5
    /// #4230 proximity trigger (radar closed, friend nearby): one `LOC` per friend per 30 s.
    public static let proximityTxIntervalSec: UInt32 = 30
    /// A friend counts as nearby until 60 s after its last BLE sighting.
    public static let proximityWindowSec: Double = 60
    /// After a `FLAG_REQ`, answer at the fast rate for 30 s.
    public static let reqWindowSec: UInt32 = 30
    /// Received fix kept in RAM for 45 s (local receive clock).
    public static let cacheTtlSec: UInt32 = 45
    /// Own GPS fix must be at most 10 s old to be sent or used.
    public static let ownFixMaxAgeSec: Double = 10
    /// On toggle OFF, `FLAG_STOP` to nearby friends that got coordinates in the last 45 s.
    public static let stopWindowSec: UInt32 = 45
    /// NET-LOC: a mailbox fix is shown while both its age and local receive age are at most 60 s.
    public static let netFixMaxAgeSec: UInt32 = 60
    /// r6 Find (9ba33e47, proposal #6829, pending core vectors): the finder sends `FLAG_REQ` every 2 s; a
    /// friend whose last `FLAG_REQ` from us arrived ≤ 3 s ago answers every 2 s instead of 5 s. No wire change.
    public static let findTxIntervalSec: UInt32 = 2
    public static let findReqFreshSec: UInt32 = 3

    // MARK: Numbers

    /// Half away from zero (`Double.rounded()`), the same as `roundHalfAway` in the reference.
    public static func roundHalfAway(_ x: Double) -> Double { x.rounded() }

    /// Degrees → `1e-7` deg quantized to the nearest 100, one rounding: `round((deg * 1e7) / 100) * 100`.
    public static func quantizeE7(_ degrees: Double) -> Int32 {
        FriendDirectionMath.quantizeCoordE7(degrees)
    }

    /// Metres → decimetres: `0` when unknown (not finite or ≤ 0), else clamped to `1...65535`.
    public static func accuracyDm(_ meters: Double) -> UInt16 {
        guard meters.isFinite, meters > 0 else { return 0 }
        let dm = roundHalfAway(meters * 10)
        return UInt16(max(1, min(65535, dm)))
    }

    // MARK: Sender (§4)

    public struct OwnFixState: Equatable, Sendable {
        public var ageSec: Double
        public var accuracyMeters: Double
        public init(ageSec: Double, accuracyMeters: Double) {
            self.ageSec = ageSec
            self.accuracyMeters = accuracyMeters
        }
        var isFresh: Bool {
            ageSec >= 0 && ageSec <= Radar3.ownFixMaxAgeSec && accuracyMeters.isFinite && accuracyMeters > 0
        }
    }

    public struct SenderInput: Equatable, Sendable {
        public var now: UInt32
        public var sharingEnabled: Bool
        public var radarOpen: Bool
        public var appForeground: Bool
        public var backgroundLocation: Bool
        public var friendHasKey: Bool
        public var friendSeenAgo: Double?
        public var lastTxAt: UInt32?
        public var reqUntil: UInt32?
        public var ownFix: OwnFixState?
        /// r6: I am in Find mode for this friend (REQ every 2 s).
        public var findMode: Bool
        /// r6: when the friend's last `FLAG_REQ` arrived (local clock), to answer a finder at 2 s.
        public var lastReqAt: UInt32?

        public init(
            now: UInt32,
            sharingEnabled: Bool,
            radarOpen: Bool,
            appForeground: Bool,
            backgroundLocation: Bool,
            friendHasKey: Bool,
            friendSeenAgo: Double?,
            lastTxAt: UInt32?,
            reqUntil: UInt32?,
            ownFix: OwnFixState?,
            findMode: Bool = false,
            lastReqAt: UInt32? = nil
        ) {
            self.now = now
            self.sharingEnabled = sharingEnabled
            self.radarOpen = radarOpen
            self.appForeground = appForeground
            self.backgroundLocation = backgroundLocation
            self.friendHasKey = friendHasKey
            self.friendSeenAgo = friendSeenAgo
            self.lastTxAt = lastTxAt
            self.reqUntil = reqUntil
            self.ownFix = ownFix
            self.findMode = findMode
            self.lastReqAt = lastReqAt
        }
    }

    public enum SenderDecision: Equatable, Sendable {
        case skip(reason: String)
        case send(flags: UInt8, coords: Bool, intervalSec: UInt32)
    }

    public static func senderDecision(_ s: SenderInput) -> SenderDecision {
        guard s.friendHasKey else { return .skip(reason: "no_key") }
        guard let seen = s.friendSeenAgo, seen >= 0, seen <= proximityWindowSec else {
            return .skip(reason: "out_of_range")
        }
        guard s.appForeground || s.backgroundLocation else { return .skip(reason: "background") }
        let requested = s.reqUntil.map { s.now < $0 } ?? false
        let radarOpen = s.radarOpen || s.findMode
        let fast = radarOpen || requested
        let peerFinding = s.lastReqAt.map { s.now >= $0 && s.now - $0 <= findReqFreshSec } ?? false
        let flags: UInt8
        let coords: Bool
        if s.sharingEnabled, s.ownFix?.isFresh == true {
            flags = radarOpen ? LocPlaintext.flagReq : 0
            coords = true
        } else if radarOpen {
            flags = LocPlaintext.flagReq | LocPlaintext.flagNoFix
            coords = false
        } else {
            return .skip(reason: s.sharingEnabled ? "no_fix" : "sharing_off")
        }
        let interval = (s.findMode || peerFinding) ? findTxIntervalSec : (fast ? minTxIntervalSec : proximityTxIntervalSec)
        // Symmetric window: a clock that went back does not block sending for longer than one interval.
        if let last = s.lastTxAt, (s.now >= last ? s.now - last : last - s.now) < interval {
            return .skip(reason: "rate")
        }
        return .send(flags: flags, coords: coords, intervalSec: interval)
    }

    public struct StopCandidate: Equatable, Sendable {
        public var id: Data
        public var hasKey: Bool
        public var seenAgo: Double?
        public var lastCoordsTxAt: UInt32?
        public init(id: Data, hasKey: Bool, seenAgo: Double?, lastCoordsTxAt: UInt32?) {
            self.id = id
            self.hasKey = hasKey
            self.seenAgo = seenAgo
            self.lastCoordsTxAt = lastCoordsTxAt
        }
    }

    /// On sharing toggle ON → OFF: friends that must get one `FLAG_STOP` now.
    public static func stopTargets(now: UInt32, friends: [StopCandidate]) -> [Data] {
        friends.filter { f in
            guard f.hasKey, let seen = f.seenAgo, seen <= proximityWindowSec, let last = f.lastCoordsTxAt else {
                return false
            }
            return now < last || now - last <= stopWindowSec
        }.map(\.id)
    }

    // MARK: Receiver (§5)

    public struct ReceivedFix: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyMeters: Double
        public var rxAt: UInt32
    }

    public struct ReceiverEntry: Equatable, Sendable {
        public var fix: ReceivedFix?
        public var reqUntil: UInt32?
        /// r6: local time of the last `FLAG_REQ` (a finder repeats it every 2 s).
        public var lastReqAt: UInt32?
        public init(fix: ReceivedFix? = nil, reqUntil: UInt32? = nil, lastReqAt: UInt32? = nil) {
            self.fix = fix
            self.reqUntil = reqUntil
            self.lastReqAt = lastReqAt
        }
    }

    /// Applies one decrypted, validated, replay-checked plaintext. RAM only.
    public static func applyReceived(_ entry: ReceiverEntry?, _ p: LocPlaintext, now: UInt32) -> ReceiverEntry {
        var e = entry ?? ReceiverEntry()
        if p.locFlags == LocPlaintext.flagStop { return ReceiverEntry() }
        if p.isRequest {
            e.reqUntil = now &+ reqWindowSec
            e.lastReqAt = now
        }
        if (p.locFlags & LocPlaintext.flagNoFix) == 0 {
            e.fix = ReceivedFix(
                latitude: Double(p.latE7) / 1e7,
                longitude: Double(p.lonE7) / 1e7,
                accuracyMeters: Double(p.accuracyDm) / 10,
                rxAt: now
            )
        }
        return e
    }

    public static func cachedFix(_ entry: ReceiverEntry?, now: UInt32) -> ReceivedFix? {
        guard let f = entry?.fix, now < f.rxAt || now - f.rxAt <= cacheTtlSec else { return nil }
        return f
    }

    public static func answersRequest(_ entry: ReceiverEntry?, now: UInt32) -> Bool {
        guard let until = entry?.reqUntil else { return false }
        return now < until
    }

    // MARK: Radar source (§6)

    public struct OwnPosition: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyMeters: Double
        public var ageSec: Double
        public init(latitude: Double, longitude: Double, accuracyMeters: Double, ageSec: Double) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyMeters = accuracyMeters
            self.ageSec = ageSec
        }
    }

    public struct NetFix: Equatable, Sendable {
        public var latitude: Double
        public var longitude: Double
        public var accuracyMeters: Double
        public var createdAt: UInt32
        public var rxAt: UInt32?
        public init(latitude: Double, longitude: Double, accuracyMeters: Double, createdAt: UInt32, rxAt: UInt32?) {
            self.latitude = latitude
            self.longitude = longitude
            self.accuracyMeters = accuracyMeters
            self.createdAt = createdAt
            self.rxAt = rxAt
        }
    }

    public enum SourceKind: String, Equatable, Sendable {
        case uwb, gps, net, rssi
    }

    public struct Selection: Equatable, Sendable {
        public var kind: SourceKind
        /// The source to feed `RadarDirectionMath.evaluate` (`.gps` for both BLE and NET GPS).
        public var source: RadarDirectionSource
        /// NET only: seconds since the friend's `created_at`.
        public var ageSec: UInt32?
    }

    /// Precedence: UWB > BLE GPS (peer fix ≤ 45 s, own fix ≤ 10 s) > NET GPS (≤ 60 s) > RSSI ring.
    public static func selectSource(
        now: UInt32,
        uwb: (bearingDegrees: Double, distanceMeters: Double)?,
        own: OwnPosition?,
        entry: ReceiverEntry?,
        netFix: NetFix?,
        rssiDistanceMeters: Double?
    ) -> Selection {
        if let u = uwb, u.bearingDegrees.isFinite, u.distanceMeters.isFinite, u.distanceMeters >= 0 {
            return Selection(kind: .uwb, source: .uwb(bearingDegrees: u.bearingDegrees, distanceMeters: u.distanceMeters), ageSec: nil)
        }
        let ownOk = own.map { $0.ageSec >= 0 && $0.ageSec <= ownFixMaxAgeSec } ?? false
        if ownOk, let o = own, let peer = cachedFix(entry, now: now) {
            return Selection(
                kind: .gps,
                source: .gps(
                    selfLat: o.latitude, selfLon: o.longitude, selfAccuracyMeters: o.accuracyMeters,
                    peerLat: peer.latitude, peerLon: peer.longitude, peerAccuracyMeters: peer.accuracyMeters
                ),
                ageSec: nil
            )
        }
        if ownOk, let o = own, let n = netFix {
            let age = now > n.createdAt ? now - n.createdAt : 0
            let rxAge: UInt32 = n.rxAt.map { now > $0 ? now - $0 : 0 } ?? 0
            if age <= netFixMaxAgeSec, rxAge <= netFixMaxAgeSec {
                return Selection(
                    kind: .net,
                    source: .gps(
                        selfLat: o.latitude, selfLon: o.longitude, selfAccuracyMeters: o.accuracyMeters,
                        peerLat: n.latitude, peerLon: n.longitude, peerAccuracyMeters: n.accuracyMeters
                    ),
                    ageSec: age
                )
            }
        }
        let d = rssiDistanceMeters.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        return Selection(kind: .rssi, source: .rssiOnly(distanceMeters: d), ageSec: nil)
    }

    // MARK: - iOS background location window (§3.1, human-lead decision)

    /// Background GPS runs only while ALL hold: sharing ON, "Always" already granted, and at least one keyed
    /// friend seen over BLE ≤ `proximityWindowSec` ago. Outside this window there is no background GPS at all.
    public static func backgroundLocationWindow(
        sharingEnabled: Bool,
        alwaysGranted: Bool,
        keyedFriendSeenAgo: [Double?]
    ) -> Bool {
        guard sharingEnabled, alwaysGranted else { return false }
        return keyedFriendSeenAgo.contains { ($0 ?? .infinity) <= proximityWindowSec }
    }

    // MARK: - Field diagnostics (#4569): why nothing was sent, and the radar hint text

    /// `relay_stats` counter for a sender skip reason (counted per friend per 1 s tick; no coordinates).
    /// `rate` is the normal pause between sends and is not counted.
    public static func skipCounterKey(_ reason: String) -> String? {
        switch reason {
        case "no_key": return "loc_skip_nokey"
        case "no_fix": return "loc_skip_nofix"
        case "sharing_off": return "loc_skip_toggle"
        case "out_of_range": return "loc_skip_notnearby"
        case "background": return "loc_skip_background"
        default: return nil
        }
    }

    public enum RadarHint: Equatable, Sendable {
        /// Friend paired before LOW-2 (no authenticated `xpk`): LOC can never be exchanged.
        case rePair
        /// The friend's position arrived, but it cannot give a reliable arrow here (no own fix, or
        /// 2 × accuracy ≥ distance on either side).
        case gpsImprecise
    }

    public static func radarHint(hasKey: Bool, hasPeerFix: Bool, plotReliable: Bool) -> RadarHint? {
        guard hasKey else { return .rePair }
        if hasPeerFix && !plotReliable { return .gpsImprecise }
        return nil
    }
}
