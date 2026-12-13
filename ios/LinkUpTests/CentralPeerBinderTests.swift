import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// RANGE-CARRIER-RX-PEER (task da438063): field run #3 refused every incoming `RANGE` carrier as
/// `wrongPeer (peer unknown)` because the write path looked the writer up by `CBCentral.identifier` in a map keyed
/// by `CBPeripheral.identifier`. These pin the binder that names the writer from its own hop-0 frames.
final class CentralPeerBinderTests: XCTestCase {
    private let central = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let other = UUID(uuidString: "66666666-7777-8888-9999-AAAAAAAAAAAA")!
    private let friend = Data([0x16, 0xFD, 0x95, 0xCA, 0x24, 0x56, 0x20, 0xAF])
    private let relayedSrc = Data([0x5E, 0x97, 0x74, 0x30, 0x3C, 0x97, 0x00, 0x95])
    private let t0 = Date(timeIntervalSince1970: 1_797_140_000)

    func testUnknownCentralHasNoPeerBeforeAnyFrame() {
        let binder = CentralPeerBinder()
        XCTAssertNil(binder.userId(for: central), "the field symptom: nothing names a fresh central")
    }

    func testHopZeroFrameBindsTheWriter() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(binder.userId(for: central), friend)
        XCTAssertNil(binder.userId(for: other), "a binding is per central, never shared")
    }

    func testRelayedFrameNeverBinds() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 1, srcId: relayedSrc, now: t0)
        XCTAssertNil(binder.userId(for: central), "a relayed frame's src_id is not the writer")
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 2, srcId: relayedSrc, now: t0)
        XCTAssertEqual(binder.userId(for: central), friend, "a later relayed frame does not overwrite the writer")
    }

    func testMalformedSrcNeverBinds() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: Data(repeating: 0, count: 8), now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: Data([1, 2, 3]), now: t0)
        XCTAssertNil(binder.userId(for: central))
    }

    func testCarrierParkedBeforeBindingIsReleasedByTheBindingFrame() {
        var binder = CentralPeerBinder()
        let carrier = Data([0x08, 0x01, 0x02])
        XCTAssertEqual(binder.park(carrier: carrier, centralId: central, now: t0), 1)
        let released = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0.addingTimeInterval(2))
        XCTAssertEqual(released, [carrier], "the carrier is delivered once the writer is named, not refused")
        XCTAssertEqual(binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0.addingTimeInterval(3)), [],
                       "released exactly once")
    }

    func testParkedCarrierExpiresAndQueueIsBounded() {
        var binder = CentralPeerBinder()
        for i in 0..<(CentralPeerBinder.parkedLimitPerCentral + 3) {
            binder.park(carrier: Data([0x08, UInt8(i)]), centralId: central, now: t0)
        }
        let late = t0.addingTimeInterval(CentralPeerBinder.parkedMaxAgeSec + 1)
        XCTAssertEqual(binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: late), [],
                       "a token older than the window is stale; never delivered late")

        var bounded = CentralPeerBinder()
        for i in 0..<(CentralPeerBinder.parkedLimitPerCentral + 3) {
            bounded.park(carrier: Data([0x08, UInt8(i)]), centralId: other, now: t0)
        }
        let released = bounded.learnVerified(centralId: other, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(released.count, CentralPeerBinder.parkedLimitPerCentral)
        XCTAssertEqual(released.last, Data([0x08, UInt8(CentralPeerBinder.parkedLimitPerCentral + 2)]), "newest kept")
    }

    func testGlobalSweepDropsParkedCarriersOfCentralsThatNeverWroteAgain() {
        var binder = CentralPeerBinder()
        for i in 0..<50 {
            binder.park(carrier: Data([0x08, UInt8(i)]), centralId: UUID(), now: t0)
        }
        XCTAssertEqual(binder.parkedCentralCount, 50)
        binder.park(carrier: Data([0x08]), centralId: central,
                    now: t0.addingTimeInterval(CentralPeerBinder.parkedMaxAgeSec + 1))
        XCTAssertEqual(binder.parkedCentralCount, 1, "review b476a32 (a): parking is swept globally, not per central")
    }

    func testParkWindowMatchesTheAskersResponseWindow() {
        XCTAssertEqual(CentralPeerBinder.parkedMaxAgeSec, 8, "= UWBRangeTokenExchange responseWindowSec default")
    }

    func testForgetDropsOnlyTheRemovedFriendsBindings() {
        var binder = CentralPeerBinder()
        let otherFriend = Data([0xB1, 1, 2, 3, 4, 5, 6, 7])
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: other, hopCount: 0, srcId: otherFriend, now: t0)
        binder.forget(userId: friend)
        XCTAssertNil(binder.userId(for: central), "a removed friend is never named again")
        XCTAssertEqual(binder.userId(for: other), otherFriend)
    }

    func testANewerVerifiedWriterOverwritesTheBinding() {
        var binder = CentralPeerBinder()
        let otherFriend = Data([0xB1, 1, 2, 3, 4, 5, 6, 7])
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: otherFriend, now: t0)
        XCTAssertEqual(binder.userId(for: central), otherFriend, "documented: newest authenticated writer wins")
    }

    func testRemoveAllForgetsBindingsAndParkedCarriers() {
        var binder = CentralPeerBinder()
        binder.park(carrier: Data([0x08]), centralId: other, now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        binder.removeAll()
        XCTAssertNil(binder.userId(for: central))
        XCTAssertEqual(binder.learnVerified(centralId: other, hopCount: 0, srcId: friend, now: t0), [])
    }
}
