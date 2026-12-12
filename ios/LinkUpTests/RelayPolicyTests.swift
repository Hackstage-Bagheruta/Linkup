import Foundation
import XCTest
@testable import LinkUp

/// TE-1 iOS (cc0aa6fc): local relay policy rules, RelayEngine hooks, LOG-v1 relay counters, and a small
/// multi-phone replay of the TE-0 dense-crowd scenario (`core/relay/sim.mjs`, preset `te1_l2_nothrottle`).
final class RelayPolicyTests: XCTestCase {
    private let now: UInt64 = 1_797_064_800

    private func id(_ n: Int) -> Data {
        Data([UInt8(0x10 + (n % 200)), 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, UInt8(n % 256)])
    }

    private func msgId(_ n: Int) -> Data {
        var value = UInt64(n) &+ 0x0100_0000_0000_0000
        return Data(bytes: &value, count: 8)
    }

    private func makeEngine(_ ownId: Data, policy: RelayPolicy = .te1, density: Int = 0) throws -> RelayEngine {
        let engine = RelayEngine(ownId: ownId, keyStore: try OrganizerKeyStore())
        engine.setRelayPolicy(policy)
        engine.setLocalDensity(density)
        return engine
    }

    private func msg(_ n: Int, src: Data, dst: Data, hop: UInt8 = 0, trace: [Data] = [], createdAt: UInt64? = nil) -> LinkUpFrame {
        LinkUpFrame(
            type: .msg,
            flags: [.needsReceipt],
            hopCount: hop,
            maxHops: 2,
            msgId: msgId(n),
            createdAt: UInt32(createdAt ?? now),
            ttlSec: 3600,
            srcId: src,
            dstId: dst,
            hopTrace: trace,
            payload: Data("hi \(n)".utf8),
            signature: nil
        )
    }

    private func stageUpdate(_ n: Int, src: Data, stage: String, createdAt: UInt64) throws -> LinkUpFrame {
        let body = try JSONEncoder().encode(StageUpdate(stage: stage, act: "Act \(n)"))
        return LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: msgId(9000 + n),
            createdAt: UInt32(createdAt),
            ttlSec: 1800,
            srcId: src,
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: BroadcastPayload(keyId: 1, kind: .stageUpdate, body: body).encode(),
            signature: Data(repeating: 0xAB, count: 64)
        )
    }

    // MARK: - Pure rules (mirror core/relay/policies.mjs)

    func testCopyBudgetAndBcastFanoutMatchTheSimulator() {
        let budget = RelayPolicy.CopyBudget()
        XCTAssertEqual([0, 10, 20, 30, 40, 50, 200].map { RelayPolicy.copyBudget(density: $0, budget) }, [4, 4, 4, 3, 3, 2, 2])
        XCTAssertEqual(RelayPolicy.bcastFanout(density: 1), 2)
        XCTAssertEqual(RelayPolicy.bcastFanout(density: 50), 6)
        XCTAssertEqual(RelayPolicy.bcastFanout(density: 200), 8)
    }

    func testPresetsAndFlags() throws {
        let suite = "relay-policy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(RelayPolicy.fromDefaults(defaults), .baseline, "TE-1 is off by default")
        XCTAssertTrue(RelayPolicy.baseline.isBaseline)

        defaults.set(true, forKey: RelayPolicy.enabledDefaultsKey)
        let te1 = RelayPolicy.fromDefaults(defaults)
        XCTAssertEqual(te1, .te1)
        XCTAssertEqual(te1.dupSuppressC, 2)
        XCTAssertEqual(te1.bcastDupSuppressC, 4)
        XCTAssertEqual(te1.copyBudget, RelayPolicy.CopyBudget(lowDensity: 10, lowL: 4, highDensity: 50, highL: 2))
        XCTAssertEqual(te1.perSourceCap, 16)
        XCTAssertEqual(te1.rssiFloorDbm, -88)
        XCTAssertEqual(te1.explorationSlots, 1)
        XCTAssertNil(te1.identityThrottle, "identity throttle is a separate flag, default off")

        defaults.set(true, forKey: RelayPolicy.identityThrottleDefaultsKey)
        XCTAssertEqual(RelayPolicy.fromDefaults(defaults).identityThrottle, RelayPolicy.IdentityThrottle(density: 30, minIntervalSec: 2.5))
    }

    func testMayOfferNeverLimitsOwnFramesOrDstDelivery() {
        let policy = RelayPolicy.te1
        let a = id(1), b = id(2), c = id(3)
        let frame = msg(1, src: a, dst: b, hop: 1, trace: [id(9)])
        // Over every limit, but own or to the dst: always offered.
        XCTAssertTrue(policy.mayOffer(frame: frame, isOwn: true, to: c, dupCount: 9, nonDstSends: 9, density: 200))
        XCTAssertTrue(policy.mayOffer(frame: frame, isOwn: false, to: b, dupCount: 9, nonDstSends: 9, density: 200))
        // Relay copy to a non-dst peer: suppression at C = 2, budget L(200) = 2.
        XCTAssertTrue(policy.mayOffer(frame: frame, isOwn: false, to: c, dupCount: 1, nonDstSends: 1, density: 200))
        XCTAssertFalse(policy.mayOffer(frame: frame, isOwn: false, to: c, dupCount: 2, nonDstSends: 0, density: 200))
        XCTAssertFalse(policy.mayOffer(frame: frame, isOwn: false, to: c, dupCount: 0, nonDstSends: 2, density: 200))
        XCTAssertTrue(policy.mayOffer(frame: frame, isOwn: false, to: c, dupCount: 0, nonDstSends: 3, density: 5), "L = 4 when sparse")
        XCTAssertTrue(RelayPolicy.baseline.mayOffer(frame: frame, isOwn: false, to: c, dupCount: 99, nonDstSends: 99, density: 999))
    }

    func testRelayedBcastIsUnlimitedUntilDenseThenLog2Fanout() throws {
        let policy = RelayPolicy.te1
        let bcast = try stageUpdate(1, src: id(1), stage: "Main", createdAt: now)
        XCTAssertTrue(policy.mayOffer(frame: bcast, isOwn: false, to: id(5), dupCount: 0, nonDstSends: 40, density: 49))
        XCTAssertTrue(policy.mayOffer(frame: bcast, isOwn: false, to: id(5), dupCount: 0, nonDstSends: 5, density: 50))
        XCTAssertFalse(policy.mayOffer(frame: bcast, isOwn: false, to: id(5), dupCount: 0, nonDstSends: 6, density: 50))
        XCTAssertTrue(policy.mayOffer(frame: bcast, isOwn: false, to: id(5), dupCount: 3, nonDstSends: 0, density: 5))
        XCTAssertFalse(policy.mayOffer(frame: bcast, isOwn: false, to: id(5), dupCount: 4, nonDstSends: 0, density: 5), "BCAST C = 4")
    }

    func testSupersedeKeyOnlyForStageUpdates() throws {
        let src = id(1)
        XCTAssertEqual(
            RelayPolicy.supersedeKey(for: try stageUpdate(1, src: src, stage: "Main", createdAt: now)),
            "stage|\(src.hexString)|Main"
        )
        let alert = LinkUpFrame(
            type: .bcast, flags: [], hopCount: 0, maxHops: 2, msgId: msgId(77), createdAt: UInt32(now), ttlSec: 600,
            srcId: src, dstId: BLEConstants.broadcastId, hopTrace: [],
            payload: BroadcastPayload(keyId: 1, kind: .alert, body: Data("Gate B closed".utf8)).encode(),
            signature: Data(repeating: 0xAB, count: 64)
        )
        XCTAssertNil(RelayPolicy.supersedeKey(for: alert), "ALERT is never superseded")
        let heatmap = LinkUpFrame(
            type: .bcast, flags: [], hopCount: 0, maxHops: 2, msgId: msgId(78), createdAt: UInt32(now), ttlSec: 300,
            srcId: src, dstId: BLEConstants.broadcastId, hopTrace: [],
            payload: BroadcastPayload(keyId: 1, kind: .heatmap, body: Data(repeating: 0, count: 9)).encode(),
            signature: Data(repeating: 0xAB, count: 64)
        )
        XCTAssertEqual(RelayPolicy.supersedeKey(for: heatmap), "heatmap|\(src.hexString)", "HEATMAP: one global snapshot per signer")
        for kind in [BroadcastKind.issueReport, .issueVote, .issueResolve] {
            let report = LinkUpFrame(
                type: .bcast, flags: [], hopCount: 0, maxHops: 2, msgId: msgId(79), createdAt: UInt32(now), ttlSec: 600,
                srcId: src, dstId: BLEConstants.broadcastId, hopTrace: [],
                payload: BroadcastPayload(keyId: 0, kind: kind, body: Data(repeating: 1, count: 20)).encode(),
                signature: Data(repeating: 0xAB, count: 64)
            )
            XCTAssertNil(RelayPolicy.supersedeKey(for: report), "LOW-6 kinds are never superseded")
        }
        XCTAssertNil(RelayPolicy.supersedeKey(for: msg(1, src: src, dst: id(2))))
    }

    // MARK: - RelayEngine hooks

    func testDuplicateSuppressionStopsNonDstOffersButKeepsDst() throws {
        let me = id(1), src = id(2), dst = id(3), other = id(4)
        let engine = try makeEngine(me, density: 5)
        let raw = try msg(1, src: src, dst: dst).encode()
        XCTAssertTrue(engine.receive(rawFrame: raw, now: now, peerId: src).relayed)
        XCTAssertEqual(engine.eligibleFrames(for: other, now: now).count, 1)

        _ = engine.receive(rawFrame: raw, now: now, peerId: other)
        XCTAssertEqual(engine.eligibleFrames(for: other, now: now).count, 1, "one duplicate is below C = 2")
        _ = engine.receive(rawFrame: raw, now: now, peerId: other)
        XCTAssertTrue(engine.eligibleFrames(for: other, now: now).isEmpty, "C = 2 duplicates: dst only")
        XCTAssertEqual(engine.eligibleFrames(for: dst, now: now).count, 1)
        XCTAssertEqual(engine.queuedFrames.first?.dupCount, 2)
        XCTAssertEqual(engine.statsSnapshot().rxDup, 2)
    }

    func testCopyBudgetShrinksWithDensity() throws {
        let me = id(1), src = id(2), dst = id(3)
        for (density, expectedCopies) in [(5, 4), (60, 2)] {
            let engine = try makeEngine(me, density: density)
            _ = engine.receive(rawFrame: try msg(1, src: src, dst: dst).encode(), now: now, peerId: src)
            var copies = 0
            for peer in 10..<20 {
                let peerId = id(peer)
                guard let frame = engine.eligibleFrames(for: peerId, now: now).first else { continue }
                engine.markSent(msgId: frame.msgId, to: peerId)
                copies += 1
            }
            XCTAssertEqual(copies, expectedCopies, "density \(density)")
            XCTAssertEqual(engine.eligibleFrames(for: dst, now: now).count, 1, "dst still gets it")
        }
    }

    func testOwnFramesAreNeverBudgetLimited() throws {
        let me = id(1)
        let engine = try makeEngine(me, density: 200)
        engine.originate(msg(1, src: me, dst: id(2)), now: now)
        for peer in 10..<30 {
            let frames = engine.eligibleFrames(for: id(peer), now: now)
            XCTAssertEqual(frames.count, 1)
            engine.markSent(msgId: frames[0].msgId, to: id(peer))
        }
    }

    func testBaselineQueueIsUnchanged() throws {
        let me = id(1), src = id(2), dst = id(3)
        let engine = try makeEngine(me, policy: .baseline, density: 200)
        let raw = try msg(1, src: src, dst: dst).encode()
        _ = engine.receive(rawFrame: raw, now: now, peerId: src)
        for _ in 0..<5 { _ = engine.receive(rawFrame: raw, now: now, peerId: id(9)) }
        for peer in 10..<30 {
            let frames = engine.eligibleFrames(for: id(peer), now: now)
            XCTAssertEqual(frames.count, 1, "baseline floods to every peer")
            engine.markSent(msgId: frames[0].msgId, to: id(peer))
        }
    }

    func testNewerStageUpdateSupersedesOlderAndOlderIsRefused() throws {
        let organizer = id(1)
        let engine = try makeEngine(organizer)
        engine.originate(try stageUpdate(1, src: organizer, stage: "Main", createdAt: now), now: now)
        engine.originate(try stageUpdate(2, src: organizer, stage: "Arena", createdAt: now), now: now)
        engine.originate(try stageUpdate(3, src: organizer, stage: "Main", createdAt: now + 60), now: now + 60)
        XCTAssertEqual(Set(engine.queuedFrames.map(\.frame.msgId)), [msgId(9002), msgId(9003)])

        engine.originate(try stageUpdate(4, src: organizer, stage: "Main", createdAt: now + 30), now: now + 61)
        XCTAssertFalse(engine.queuedFrames.contains { $0.frame.msgId == msgId(9004) }, "an older update is not queued")
        let stats = engine.statsSnapshot()
        XCTAssertEqual(stats.policyDropped, 1)
        XCTAssertEqual(stats.policyRefused, 1)

        let baseline = try makeEngine(organizer, policy: .baseline)
        baseline.originate(try stageUpdate(1, src: organizer, stage: "Main", createdAt: now), now: now)
        baseline.originate(try stageUpdate(3, src: organizer, stage: "Main", createdAt: now + 60), now: now + 60)
        XCTAssertEqual(baseline.queuedCount, 2)
    }

    func testPerSourceCapKeepsSixteenRelayCopiesPerSource() throws {
        let me = id(1), chatty = id(2)
        let engine = try makeEngine(me)
        for n in 0..<20 {
            _ = engine.receive(rawFrame: try msg(n, src: chatty, dst: id(50 + n)).encode(), now: now + UInt64(n), peerId: chatty)
        }
        _ = engine.receive(rawFrame: try msg(100, src: id(3), dst: id(4)).encode(), now: now, peerId: id(3))
        let fromChatty = engine.queuedFrames.filter { $0.frame.srcId == chatty }
        XCTAssertEqual(fromChatty.count, 16)
        XCTAssertEqual(engine.queuedFrames.filter { $0.frame.srcId == id(3) }.count, 1)
        XCTAssertEqual(Set(fromChatty.map(\.frame.msgId)), Set((4..<20).map(msgId)), "the soonest-expiring copies made room")
    }

    func testFullQueueNeverEvictsOwnFramesForRelayedOnes() throws {
        let me = id(1)
        let te1 = try makeEngine(me)
        let baseline = try makeEngine(me, policy: .baseline)
        for engine in [te1, baseline] {
            for n in 0..<BLEConstants.queueCap {
                engine.originate(msg(n, src: me, dst: id(2 + n % 50), createdAt: now), now: now)
            }
            // A relayed frame expiring later than every own frame.
            _ = engine.receive(rawFrame: try msg(999, src: id(80), dst: id(81), createdAt: now + 100).encode(), now: now + 100, peerId: id(80))
        }
        XCTAssertEqual(te1.queuedFrames.filter(\.isOwn).count, BLEConstants.queueCap)
        XCTAssertEqual(te1.statsSnapshot().policyRefused, 1)
        XCTAssertEqual(te1.statsSnapshot().evictedOwn, 0)
        XCTAssertEqual(baseline.queuedFrames.filter(\.isOwn).count, BLEConstants.queueCap - 1, "baseline evicts the soonest expiry")
        XCTAssertEqual(baseline.statsSnapshot().evictedOwn, 1)
    }

    func testClassEvictionPrefersOtherRelayedOverDstWaitingCopies() throws {
        let me = id(1)
        let engine = try makeEngine(me)
        // 255 own frames, then one hop-2 copy waiting for its dst (class 1) and one hop-1 relay copy (class 0).
        for n in 0..<(BLEConstants.queueCap - 2) {
            engine.originate(msg(n, src: me, dst: id(2 + n % 50)), now: now)
        }
        _ = engine.receive(
            rawFrame: try msg(500, src: id(60), dst: id(61), hop: 1, trace: [id(62)], createdAt: now - 100).encode(),
            now: now, peerId: id(62)
        )
        _ = engine.receive(rawFrame: try msg(501, src: id(70), dst: id(71)).encode(), now: now, peerId: id(70))
        XCTAssertEqual(engine.queuedCount, BLEConstants.queueCap)
        _ = engine.receive(rawFrame: try msg(502, src: id(72), dst: id(73)).encode(), now: now, peerId: id(72))
        let ids = Set(engine.queuedFrames.map(\.frame.msgId))
        XCTAssertTrue(ids.contains(msgId(500)), "the dst-waiting copy outranks a plain relay copy")
        XCTAssertFalse(ids.contains(msgId(501)))
        XCTAssertTrue(ids.contains(msgId(502)))
        XCTAssertEqual(engine.statsSnapshot().evictedRelayed, 1)
    }

    func testTxDoneDetailAndReceiptRtt() throws {
        let me = id(1), friend = id(2)
        let engine = try makeEngine(me)
        let frame = try XCTUnwrap(engine.originateMessage(to: friend, text: "hello", now: UInt32(now)))
        engine.markSent(msgId: frame.msgId, to: id(5))
        let detail = engine.txDoneDetail(msgId: frame.msgId, now: now + 2)
        XCTAssertEqual(detail["sent_count"], .int(1))
        XCTAssertEqual(detail["own"], .bool(true))
        XCTAssertEqual(detail["q_age_ms"], .int(2000))

        let receipt = LinkUpFrame(
            type: .receipt, flags: [], hopCount: 0, maxHops: 2, msgId: msgId(4242), createdAt: UInt32(now + 7),
            ttlSec: 3600, srcId: friend, dstId: me, hopTrace: [], payload: frame.msgId, signature: nil
        )
        _ = engine.receive(rawFrame: try receipt.encode(), now: now + 7, peerId: friend)
        XCTAssertEqual(engine.queuedCount, 0)
        XCTAssertEqual(engine.statsSnapshot().receiptPurges, 1)
    }

    // MARK: - TE-0 dense-crowd replay

    /// A clique of phones all in range of each other, each sending one chat message. Every round each phone opens
    /// up to 4 connections to random peers and writes every eligible frame (as the BLE manager does). Compares
    /// delivery and transfers for baseline and TE-1, like `core/relay/sim.mjs` at high density.
    private func replayDenseCrowd(policy: RelayPolicy, phones: Int, rounds: Int) throws -> (delivered: Int, transfers: Int, ownEvicted: Int) {
        let ids = (0..<phones).map(id)
        let engines = try ids.map { try makeEngine($0, policy: policy, density: phones - 1) }
        for i in 0..<phones {
            engines[i].originate(msg(i, src: ids[i], dst: ids[(i + 7) % phones]), now: now)
        }
        var rng = SplitMix64(seed: 42)
        var delivered = Set<Data>()
        var transfers = 0
        for round in 0..<rounds {
            let t = now + UInt64(round)
            for i in 0..<phones {
                var peers = Set<Int>()
                while peers.count < 4 {
                    let p = Int(rng.next() % UInt64(phones))
                    if p != i { peers.insert(p) }
                }
                for p in peers.sorted() {
                    for frame in engines[i].eligibleFrames(for: ids[p], now: t) {
                        transfers += 1
                        let outcome = engines[p].receive(rawFrame: try frame.encode(), now: t, peerId: ids[i])
                        engines[i].markSent(msgId: frame.msgId, to: ids[p])
                        if let got = outcome.deliveredFrame, got.type == .msg, got.dstId == ids[p] {
                            delivered.insert(got.msgId)
                        }
                    }
                }
            }
        }
        let ownEvicted = engines.map { $0.statsSnapshot().evictedOwn }.reduce(0, +)
        return (delivered.count, transfers, ownEvicted)
    }

    func testDenseCrowdReplayCutsTransfersWithoutLosingDelivery() throws {
        let phones = 40
        let baseline = try replayDenseCrowd(policy: .baseline, phones: phones, rounds: 30)
        let te1 = try replayDenseCrowd(policy: .te1, phones: phones, rounds: 30)
        XCTAssertEqual(baseline.delivered, phones)
        XCTAssertEqual(te1.delivered, phones, "TE-1 keeps delivery")
        XCTAssertLessThan(Double(te1.transfers), 0.5 * Double(baseline.transfers), "TE-1 at least halves transfers")
        XCTAssertEqual(te1.ownEvicted, 0)
    }
}

/// Deterministic PRNG for the replay (SplitMix64).
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
