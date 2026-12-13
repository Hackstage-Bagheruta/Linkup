import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// Cross-model review of `fix/range-carrier-central-peer` @ `b476a32` (task da438063, RANGE-CARRIER-RX-PEER).
///
/// These are the tests the branch does not have. They pin the three things that decide whether the binder is
/// safe, not the seven that prove it works:
///
/// 1. **The binder has no way to verify what it binds.** `learn(centralId:hopCount:srcId:now:)` takes a
///    `src_id` and a `hop_count` and nothing else — no signature, no key, no pairing membership, not even a
///    flag saying "this frame verified". So *any* structurally decodable hop-0 write seeds the binding, and
///    the manager calls `learn` before anything can refuse the frame. Verified here as behaviour, with the
///    call site in `LinkUpBLEManager.didReceiveWrite` cited in the review.
/// 2. **Stale parked carriers are only pruned by their own central.** `park` prunes the queue of the central
///    it is called for; nothing prunes the *map*. A central that parks and never returns keeps its entries
///    for the life of the transport, and the map is keyed by an attacker-chosen handle.
/// 3. **Nothing forgets a binding when a friend is removed**, because there is no API for it: `removeAll()`
///    is transport-scoped, so a binding to an unpaired/removed friend survives until the radio stops.
final class CentralPeerBinderReviewTests: XCTestCase {
    private let central = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let attackerCentral = UUID(uuidString: "DEADBEEF-0000-0000-0000-000000000001")!
    private let friend = Data([0x16, 0xFD, 0x95, 0xCA, 0x24, 0x56, 0x20, 0xAF])
    private let t0 = Date(timeIntervalSince1970: 1_797_140_000)

    /// REVIEW-R1: the seed is unauthenticated by construction. A stranger writes a hop-0 frame whose `src_id`
    /// is the victim's `user_id` — nothing in this API can refuse it, and the binder then answers `writerUserId`
    /// with the victim's id, which is exactly the value `UWBRangeTokenExchange.acceptResponse` compares against
    /// `job.friendID` (`UWBRangeTokenExchange.swift:253`).
    func testUnverifiedWriterCanClaimAPairedIdentity() {
        var binder = CentralPeerBinder()
        // The attacker only has to produce a well-formed frame: src_id = the friend's user_id, hop 0.
        _ = binder.learn(centralId: attackerCentral, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(
            binder.userId(for: attackerCentral),
            friend,
            """
            EXPLOIT: the binder accepts an unproven src_id. Combined with `accept(carrier, from: peer)` this \
            makes the attacker's carrier indistinguishable from the friend's: `peerID == job.friendID` passes \
            and the attacker's discovery token is accepted (or, on the request leg, our token is handed back).
            Fix: seed only from a frame that verified (signature under src_id's key) and whose src_id is a paired
            friend — i.e. call learn() from the verified path, never from `didReceiveWrite`.
            """
        )
    }

    /// REVIEW-R2: the same write path also lets a *non-friend* claim a non-friend id, which is refused one
    /// layer up (`unpairedPeer`), so the practical blast radius is limited to identities that ARE paired.
    func testOnlyPairedIdentitiesAreWorthSpoofing() {
        var binder = CentralPeerBinder()
        let stranger = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x00, 0x11])
        _ = binder.learn(centralId: attackerCentral, hopCount: 0, srcId: stranger, now: t0)
        XCTAssertEqual(binder.userId(for: attackerCentral), stranger, "any 8-byte src_id binds, paired or not")
    }

    /// REVIEW-R3: stale parked carriers are never pruned unless that same central comes back. A central that
    /// parks four carriers and disconnects keeps them forever (no global age sweep, no cap on the number of
    /// centrals), so `parked` grows with every handle an attacker opens.
    func testParkedCarriersOfAVanishedCentralAreNeverReclaimed() {
        var binder = CentralPeerBinder()
        binder.park(carrier: Data([0x08, 0x01]), centralId: attackerCentral, now: t0)

        // Ten minutes and many other centrals later, the entry is still there: nothing sweeps it, and the age
        // check only runs inside park()/learn() *for that same central*.
        for i in 0..<200 {
            let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i))!
            binder.park(carrier: Data([0x08, 0x02]), centralId: id, now: t0.addingTimeInterval(600))
        }
        XCTAssertEqual(
            binder.learn(centralId: attackerCentral, hopCount: 0, srcId: friend, now: t0.addingTimeInterval(600)),
            [],
            "the carrier itself is correctly dropped as stale when the binding finally appears"
        )
        XCTAssertEqual(
            binder.park(carrier: Data([0x08, 0x03]), centralId: attackerCentral, now: t0.addingTimeInterval(600)),
            1,
            """
            MEMORY: 201 distinct centrals x 4 carriers is retained for the lifetime of the transport, because
            `parked` is only ever pruned per-central. The map needs a global sweep (drop entries older than
            parkedMaxAgeSec whenever park() runs) or a cap on the number of tracked centrals.
            """
        )
    }

    /// REVIEW-R4: a binding outlives the friendship. `removeAll()` is the only forgetting operation and it is
    /// wired to transport stop (`LinkUpBLEManager.swift:375`), not to friend removal; there is no
    /// `forget(userId:)`, so after unpairing a friend the binder keeps answering with their id.
    func testBindingSurvivesFriendRemovalBecauseNoForgetApiExists() {
        var binder = CentralPeerBinder()
        _ = binder.learn(centralId: central, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(binder.userId(for: central), friend)

        // "the friend was removed": the only API that can express it is removeAll(), i.e. stop the radio.
        binder.removeAll()
        XCTAssertNil(binder.userId(for: central), "removeAll is all-or-nothing: it also drops every other friend")

        _ = binder.learn(centralId: central, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(
            binder.userId(for: central),
            friend,
            "a re-learn after removal re-binds the same id — attribution to a removed friend is not preventable today"
        )
    }

    /// REVIEW-R5: a bound central keeps its binding across later relayed writes (good), but the first binding
    /// wins only until another hop-0 write arrives — a second hop-0 claim silently overwrites the first, so a
    /// spoof can also *steal* a central from the friend it legitimately belongs to.
    func testSecondHopZeroClaimSilentlyOverwritesTheFirst() {
        var binder = CentralPeerBinder()
        _ = binder.learn(centralId: central, hopCount: 0, srcId: friend, now: t0)
        let impostor = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        _ = binder.learn(centralId: central, hopCount: 0, srcId: impostor, now: t0.addingTimeInterval(1))
        XCTAssertEqual(
            binder.userId(for: central),
            impostor,
            "there is no 'first binding wins' rule: the friend's own central can be re-pointed at any 8-byte id"
        )
    }
}
