import Foundation

/// RANGE-CARRIER-RX-PEER (task da438063, field run #3): who wrote to our inbox, as a `user_id`.
///
/// A `RANGE` (0x08) carrier is written to us while we are the GATT *peripheral*, so CoreBluetooth names the
/// writer by its `CBCentral.identifier`. The only identity map the transport kept was keyed by the
/// `CBPeripheral.identifier` it learns in the *central* role (the IDENTITY read), and on iOS those two UUIDs are
/// different handles for the same phone. The lookup was therefore structurally nil on the write path: every
/// carrier reached `UWBRangeTokenExchange` with `peer: nil` and was refused as `wrongPeer (peer unknown)`, and
/// every `rx_frame` in the field log had `"peer": null`.
///
/// This binder learns `centralId -> user_id` ONLY from a frame that central wrote which has already been
/// AUTHENTICATED as coming from a paired friend: the caller (`AppState`, after `LocationSharing` opened a `LOC`
/// with that friend's static X25519 key) passes the verified `src_id` together with `hop_count`. A raw, merely
/// decodable write never binds (review of b476a32, docs/ops/REVIEW-range-carrier-central-peer.md: an unverified
/// hop-0 frame claiming a friend's `src_id` would have let a third phone receive our NI token as that friend).
/// `hop_count == 0` means the writer originated it, so its `src_id` is the writer; a relayed frame never binds.
/// A later verified hop-0 frame from the same central overwrites the binding (the newest authenticated writer
/// wins - a central handle is only ever one phone at a time).
///
/// A carrier that arrives before the binding is parked (bounded per central AND globally by age) and released by
/// the verified frame that creates the binding, instead of being refused. `forget(userId:)` drops a removed
/// friend's bindings. Foundation-only, so the pure Linux lane can run its tests.
struct CentralPeerBinder {
    static let parkedLimitPerCentral = 4
    /// Equal to the asker's `UWBRangeTokenExchange.responseWindowSec` (8 s): a carrier parked longer than the
    /// window it answers can only be judged stale, so holding it longer is dead weight.
    static let parkedMaxAgeSec: TimeInterval = 8

    private(set) var userIdByCentralId: [UUID: Data] = [:]
    private var parked: [UUID: [(carrier: Data, at: Date)]] = [:]

    func userId(for centralId: UUID) -> Data? {
        userIdByCentralId[centralId]
    }

    /// Learns from a frame written by `centralId` that the caller has ALREADY authenticated as `srcId` (a paired
    /// friend). Returns the carriers that were waiting for this binding (oldest first, expired ones dropped), so
    /// the caller can deliver them now.
    mutating func learnVerified(centralId: UUID, hopCount: UInt8, srcId: Data, now: Date) -> [Data] {
        guard hopCount == 0, srcId.count == 8, srcId.contains(where: { $0 != 0 }) else { return [] }
        userIdByCentralId[centralId] = srcId
        guard let waiting = parked.removeValue(forKey: centralId) else { return [] }
        return waiting.filter { now.timeIntervalSince($0.at) <= Self.parkedMaxAgeSec }.map(\.carrier)
    }

    /// Parks a carrier from a central we cannot name yet. Bounded per central; returns how many are parked.
    @discardableResult
    mutating func park(carrier: Data, centralId: UUID, now: Date) -> Int {
        sweep(now: now)
        var queue = (parked[centralId] ?? []).filter { now.timeIntervalSince($0.at) <= Self.parkedMaxAgeSec }
        queue.append((carrier, now))
        if queue.count > Self.parkedLimitPerCentral {
            queue.removeFirst(queue.count - Self.parkedLimitPerCentral)
        }
        parked[centralId] = queue
        return queue.count
    }

    /// Global age sweep: a central that parked once and never wrote again must not be retained for the life of
    /// the transport.
    mutating func sweep(now: Date) {
        for (central, queue) in parked {
            let kept = queue.filter { now.timeIntervalSince($0.at) <= Self.parkedMaxAgeSec }
            parked[central] = kept.isEmpty ? nil : kept
        }
    }

    /// The friend was removed: no central may keep naming them.
    mutating func forget(userId: Data) {
        userIdByCentralId = userIdByCentralId.filter { $0.value != userId }
    }

    var parkedCentralCount: Int { parked.count }

    /// Drops everything; a stopped transport has no live links.
    mutating func removeAll() {
        userIdByCentralId.removeAll()
        parked.removeAll()
    }
}
