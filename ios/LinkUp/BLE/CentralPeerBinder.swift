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
/// This binder learns `centralId -> user_id` from what that central itself writes: an ordinary LinkUp frame with
/// `hop_count == 0` was originated by the writer, so its `src_id` is the writer's `user_id`. A relayed frame
/// (`hop_count > 0`) carries someone else's `src_id` and is never used. A carrier that arrives before any such
/// frame is parked (bounded, short-lived) and released the moment the binding appears, instead of being refused.
///
/// Trust: the binding only decides *which friend a carrier is attributed to*. The exchange still refuses an
/// unpaired peer, and an attributed token only ever starts an NI session with the friend Find has open, so a
/// wrong binding can at worst produce a refused/stale exchange - never a session with a stranger's token.
/// Foundation-only, so the pure Linux lane can run its tests.
struct CentralPeerBinder {
    static let parkedLimitPerCentral = 4
    static let parkedMaxAgeSec: TimeInterval = 15

    private(set) var userIdByCentralId: [UUID: Data] = [:]
    private var parked: [UUID: [(carrier: Data, at: Date)]] = [:]

    func userId(for centralId: UUID) -> Data? {
        userIdByCentralId[centralId]
    }

    /// Learns from a decoded ordinary frame written by `centralId`. Returns the carriers that were waiting for
    /// this binding (oldest first, expired ones dropped), so the caller can deliver them now.
    mutating func learn(centralId: UUID, hopCount: UInt8, srcId: Data, now: Date) -> [Data] {
        guard hopCount == 0, srcId.count == 8, srcId.contains(where: { $0 != 0 }) else { return [] }
        userIdByCentralId[centralId] = srcId
        guard let waiting = parked.removeValue(forKey: centralId) else { return [] }
        return waiting.filter { now.timeIntervalSince($0.at) <= Self.parkedMaxAgeSec }.map(\.carrier)
    }

    /// Parks a carrier from a central we cannot name yet. Bounded per central; returns how many are parked.
    @discardableResult
    mutating func park(carrier: Data, centralId: UUID, now: Date) -> Int {
        var queue = (parked[centralId] ?? []).filter { now.timeIntervalSince($0.at) <= Self.parkedMaxAgeSec }
        queue.append((carrier, now))
        if queue.count > Self.parkedLimitPerCentral {
            queue.removeFirst(queue.count - Self.parkedLimitPerCentral)
        }
        parked[centralId] = queue
        return queue.count
    }

    /// Drops everything; a stopped transport has no live links.
    mutating func removeAll() {
        userIdByCentralId.removeAll()
        parked.removeAll()
    }
}
