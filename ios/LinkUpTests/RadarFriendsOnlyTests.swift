import Foundation
import XCTest
@testable import LinkUp

/// RADAR-4 (123f37f3): the radar plots ONLY paired friends; unpaired LinkUp phones never reach the dots,
/// the dashed rings, the RADAR-1b slots or the "?" hint.
final class RadarFriendsOnlyTests: XCTestCase {
    private func peer(_ byte: UInt8, _ name: String, meters: Double = 8) -> RadarPeer {
        RadarPeer(
            userId: Data(repeating: byte, count: 8),
            displayName: name,
            rawRSSI: -70,
            smoothedRSSI: -70,
            estimatedMeters: meters,
            peripheralId: UUID()
        )
    }

    private let ringOnly: (RadarPeer) -> RadarFriendPlot = { .distanceRingOnly(distanceMeters: $0.estimatedMeters) }

    func testUnpairedPeerNeverReachesThePlot() {
        let friend = peer(0x01, "Ana")
        let stranger = peer(0x02, "Stranger")
        let friendIds: Set<Data> = [friend.userId]
        let entries = RadarPlotEntries.make(peers: [stranger, friend], isPaired: { friendIds.contains($0) }, plot: ringOnly)

        XCTAssertEqual(entries.evaluated.map(\.peer.userId), [friend.userId])
        XCTAssertEqual(entries.ringOnly.map(\.peer.userId), [friend.userId])
        XCTAssertEqual(RadarPlotEntries.friends([stranger, friend], isPaired: { friendIds.contains($0) }), [friend])
    }

    func testOnlyUnpairedPeersMeansEmptyPlotAndNoHint() {
        let entries = RadarPlotEntries.make(
            peers: [peer(0x02, "Stranger"), peer(0x03, "Other")],
            isPaired: { _ in false },
            plot: ringOnly
        )
        XCTAssertTrue(entries.evaluated.isEmpty)
        XCTAssertTrue(entries.ringOnly.isEmpty)
        XCTAssertFalse(entries.hasRingOnly, "no \"?\" hint for strangers")
    }

    func testRingOnlySlotsAreSpreadOverFriendsOnly() {
        let bea = peer(0x05, "bea", meters: 4)
        let ana = peer(0x06, "Ana", meters: 12)
        let strangers = (0x10..<0x14).map { peer(UInt8($0), "Aaron \($0)") }
        let friendIds: Set<Data> = [bea.userId, ana.userId]
        let entries = RadarPlotEntries.make(
            peers: strangers + [bea, ana],
            isPaired: { friendIds.contains($0) },
            plot: ringOnly
        )

        // Slot order: name (case-insensitive), then user_id; strangers take no slot.
        XCTAssertEqual(entries.ringOnly.map(\.peer.userId), [ana.userId, bea.userId])
        XCTAssertEqual(entries.ringOnly.map(\.distanceMeters), [12, 4])
        XCTAssertTrue(entries.hasRingOnly)

        // Two friends → two opposite slots, the same as with no strangers around.
        let alone = RadarPlotEntries.make(peers: [bea, ana], isPaired: { friendIds.contains($0) }, plot: ringOnly)
        XCTAssertEqual(alone.ringOnly.map(\.peer.userId), entries.ringOnly.map(\.peer.userId))
        let slots = entries.ringOnly.enumerated().map { index, entry in
            RadarDirectionMath.unknownDirectionSlotPoint(
                slotIndex: index, totalCount: entries.ringOnly.count,
                distanceMeters: entry.distanceMeters, maxDistance: 25, maxRadius: 100
            )
        }
        XCTAssertEqual(slots.count, 2)
    }

    func testReliableBearingFriendIsPlottedButTakesNoRingSlot() {
        let friend = peer(0x01, "Ana")
        let ringFriend = peer(0x02, "Bea")
        let stranger = peer(0x03, "Stranger")
        let paired: Set<Data> = [friend.userId, ringFriend.userId]
        let entries = RadarPlotEntries.make(
            peers: [friend, ringFriend, stranger],
            isPaired: { paired.contains($0) },
            plot: { p in
                p.userId == friend.userId
                    ? .reliableBearing(absoluteBearingDegrees: 90, relativeBearingDegrees: 90, distanceMeters: 6, source: .uwb)
                    : .distanceRingOnly(distanceMeters: p.estimatedMeters)
            }
        )
        XCTAssertEqual(entries.evaluated.map(\.peer.userId), [friend.userId, ringFriend.userId])
        XCTAssertEqual(entries.ringOnly.map(\.peer.userId), [ringFriend.userId])
    }
}
