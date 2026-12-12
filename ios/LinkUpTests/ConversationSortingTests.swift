import Foundation
import XCTest
@testable import LinkUp

final class ConversationSortingTests: XCTestCase {

    // MARK: - Helpers

    private func makeId(_ hex: String) throws -> Data {
        try XCTUnwrap(Data(hexString: hex))
    }

    // MARK: - Test 1: No Messages -> Deterministic pairedAt Descending (+ Name / ID Tie-Breaks)

    func testFriendsWithoutMessagesSortedByPairedAtDescendingThenName() throws {
        let idA = try makeId("a1a1a1a1a1a1a1a1")
        let idB = try makeId("b2b2b2b2b2b2b2b2")
        let idC = try makeId("c3c3c3c3c3c3c3c3")
        let idD = try makeId("d4d4d4d4d4d4d4d4")

        let base = Date(timeIntervalSince1970: 1_797_064_800)
        let friendA = PairedFriend(id: idA, displayName: "Alex", pairedAt: base)
        let friendB = PairedFriend(id: idB, displayName: "Bella", pairedAt: base.addingTimeInterval(60))
        let friendC = PairedFriend(id: idC, displayName: "charlie", pairedAt: base.addingTimeInterval(60))
        let friendD = PairedFriend(id: idD, displayName: "Dana", pairedAt: base.addingTimeInterval(120))

        let sorted = AppState.sortPairedFriends(
            [friendA, friendC, friendB, friendD],
            messages: []
        )

        // Dana (t+120) -> Bella (t+60, "Bella" < "charlie") -> charlie (t+60) -> Alex (t+0)
        XCTAssertEqual(sorted.map(\.id), [idD, idB, idC, idA])
    }

    // MARK: - Test 2: Sending a Message Moves Friend to Index 0

    func testSendingMessageMovesFriendToTop() throws {
        let me = try makeId("0101010101010101")
        let idA = try makeId("a1a1a1a1a1a1a1a1")
        let idB = try makeId("b2b2b2b2b2b2b2b2")
        let msgId = try makeId("1010101010101010")

        let base = Date(timeIntervalSince1970: 1_797_064_800)
        let friendA = PairedFriend(id: idA, displayName: "Alex", pairedAt: base.addingTimeInterval(100))
        let friendB = PairedFriend(id: idB, displayName: "Bella", pairedAt: base)

        let outgoingToB = ChatMessage(
            id: msgId,
            senderId: me,
            recipientId: idB,
            text: "Meet at Main Stage!",
            createdAt: base.addingTimeInterval(200),
            isOutgoing: true
        )

        let sorted = AppState.sortPairedFriends(
            [friendA, friendB],
            messages: [outgoingToB],
            interactionSequenceByPeerId: [idB: 1]
        )

        XCTAssertEqual(sorted.first?.id, idB)
        XCTAssertEqual(sorted.map(\.id), [idB, idA])
    }

    // MARK: - Test 3: Receiving a Message Moves That Friend Above Previously Messaged Friend

    func testReceivingMessageMovesSenderToTopAbovePreviousConversation() throws {
        let me = try makeId("0101010101010101")
        let idA = try makeId("a1a1a1a1a1a1a1a1")
        let idB = try makeId("b2b2b2b2b2b2b2b2")
        let msgId1 = try makeId("1111111111111111")
        let msgId2 = try makeId("2222222222222222")

        let base = Date(timeIntervalSince1970: 1_797_064_800)
        let friendA = PairedFriend(id: idA, displayName: "Alex", pairedAt: base)
        let friendB = PairedFriend(id: idB, displayName: "Bella", pairedAt: base.addingTimeInterval(10))

        let sentToA = ChatMessage(
            id: msgId1,
            senderId: me,
            recipientId: idA,
            text: "On my way",
            createdAt: base.addingTimeInterval(100),
            isOutgoing: true
        )
        let receivedFromB = ChatMessage(
            id: msgId2,
            senderId: idB,
            recipientId: me,
            text: "Near Garden Stage!",
            createdAt: base.addingTimeInterval(120),
            isOutgoing: false
        )

        // Even if messages array is passed unsorted, max(createdAt) per peer wins
        let sorted = AppState.sortPairedFriends(
            [friendA, friendB],
            messages: [receivedFromB, sentToA],
            interactionSequenceByPeerId: [idA: 1, idB: 2]
        )

        XCTAssertEqual(sorted.map(\.id), [idB, idA])
    }

    // MARK: - Test 4: Same-Timestamp Tie-Break Uses Monotonic Interaction Sequence

    func testSameTimestampTieBreakPrefersMostRecentInteraction() throws {
        let me = try makeId("0101010101010101")
        let idA = try makeId("a1a1a1a1a1a1a1a1")
        let idB = try makeId("b2b2b2b2b2b2b2b2")
        let msgId1 = try makeId("1111111111111111")
        let msgId2 = try makeId("2222222222222222")

        let exactSameTime = Date(timeIntervalSince1970: 1_797_064_900)
        let friendA = PairedFriend(id: idA, displayName: "Alex", pairedAt: exactSameTime)
        let friendB = PairedFriend(id: idB, displayName: "Bella", pairedAt: exactSameTime.addingTimeInterval(-60))

        let msgA = ChatMessage(
            id: msgId1,
            senderId: me,
            recipientId: idA,
            text: "Ping A",
            createdAt: exactSameTime,
            isOutgoing: true
        )
        let msgB = ChatMessage(
            id: msgId2,
            senderId: idB,
            recipientId: me,
            text: "Reply B",
            createdAt: exactSameTime,
            isOutgoing: false
        )

        // Interacted with A (seq 1), then B (seq 2) in the exact same second
        let sorted = AppState.sortPairedFriends(
            [friendA, friendB],
            messages: [msgA, msgB],
            interactionSequenceByPeerId: [idA: 1, idB: 2]
        )

        XCTAssertEqual(sorted.map(\.id), [idB, idA])
    }

    // MARK: - Test 5: Friends With Any Message Always Precede Friends With No Messages

    func testFriendsWithMessagesAlwaysAppearBeforeFriendsWithoutMessages() throws {
        let me = try makeId("0101010101010101")
        let idOld = try makeId("a1a1a1a1a1a1a1a1")
        let idNew = try makeId("b2b2b2b2b2b2b2b2")
        let msgId = try makeId("3333333333333333")

        let base = Date(timeIntervalSince1970: 1_797_064_800)
        let olderPairedWithMsg = PairedFriend(id: idOld, displayName: "Zoe", pairedAt: base)
        let newerPairedNoMsg = PairedFriend(id: idNew, displayName: "Aaron", pairedAt: base.addingTimeInterval(3600))

        let oldMessage = ChatMessage(
            id: msgId,
            senderId: me,
            recipientId: idOld,
            text: "Earlier chat",
            createdAt: base.addingTimeInterval(5),
            isOutgoing: true
        )

        let sorted = AppState.sortPairedFriends(
            [newerPairedNoMsg, olderPairedWithMsg],
            messages: [oldMessage],
            interactionSequenceByPeerId: [idOld: 1]
        )

        XCTAssertEqual(sorted.map(\.id), [idOld, idNew])
    }

    // MARK: - Test 6: End-to-End AppState Conversation Sorting on Send & Receive

    @MainActor
    func testAppStateSortedPairedFriendsUpdatesOnSendAndReceive() throws {
        let suiteName = "org.linkup.tests.conversationsort.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let dedupURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dedup-\(UUID().uuidString).json")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: dedupURL)
        }

        let appState = AppState(userDefaults: defaults, dedupStorageURL: dedupURL)

        let idA = try makeId("a1a1a1a1a1a1a1a1")
        let idB = try makeId("b2b2b2b2b2b2b2b2")
        let idC = try makeId("c3c3c3c3c3c3c3c3")

        let base = Date(timeIntervalSince1970: 1_797_064_800)
        let friendA = PairedFriend(id: idA, displayName: "Alex", pairedAt: base)
        let friendB = PairedFriend(id: idB, displayName: "Bella", pairedAt: base.addingTimeInterval(10))
        let friendC = PairedFriend(id: idC, displayName: "Chris", pairedAt: base.addingTimeInterval(20))
        appState.pairedFriends = [friendA, friendB, friendC]

        // Initially no messages: pairedAt descending -> C, B, A
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idC, idB, idA])

        // Send a message to Alex (idA) -> Alex jumps to index 0
        XCTAssertTrue(appState.sendMessage(to: friendA, text: "Hey Alex!"))
        XCTAssertEqual(appState.sortedPairedFriends.first?.id, idA)
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idA, idC, idB])

        // Receive a wire MSG frame from Bella (idB) at the current second (or later) -> Bella jumps to index 0
        let nowSec = UInt32(Date().timeIntervalSince1970)
        let incomingMsgId = try makeId("4444444444444444")
        let incomingFrame = LinkUpFrame(
            type: .msg,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: incomingMsgId,
            createdAt: nowSec,
            ttlSec: 3600,
            srcId: idB,
            dstId: appState.ownUserId,
            hopTrace: [],
            payload: Data("Hey from Bella!".utf8),
            signature: nil
        )
        appState.handleIncomingRawFrame(try incomingFrame.encode())

        // Bella is now at index 0 (even if within the same second as Alex's send, via interactionSequence tie-break)
        XCTAssertEqual(appState.sortedPairedFriends.map(\.id), [idB, idA, idC])
        XCTAssertEqual(appState.messages(for: friendB).last?.text, "Hey from Bella!")
    }
}
